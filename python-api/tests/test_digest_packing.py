"""The recording digest's packing rules, and the pure helpers its collector uses.

``build_digest`` ranks a recording's facts for a question and packs them into a
token budget; ``tests/test_digest.py`` pins its headline rules. This file pins
the rest of what ``get_recording_digest`` promises in
``docs/book/src/reference/mcp-tools.md`` and what ``codetracer/digest.py``
states in its comments:

* the budget: 200 to 8000 tokens, 1500 by default, a token being four
  characters rounded up; the digest never exceeds it, and a section (or a more
  detailed level of one) that needs exactly the budget still fits;
* the whole order of the seven sections for each intent of the question;
* the ``next:`` line and the JSON format's fields (``budget``, ``used``,
  ``intent``, ``sections``, ``omitted``, ``next``);
* the ``focus`` forms, and the focus a question names;
* how a failure is found: error events first, then a stderr write that carries
  a failure marker, the message the failure is reported with, and an exception
  seen only as the ``Raw`` or ``Error`` return value of every call it unwound
  (a Python recording keeps no traceback for an uncaught exception, so
  ``raising_call`` reads the call trace's return values).

Every input is plain data (facts, ``codetracer.types`` values, event lists);
nothing here stands in for a trace. Collection from real recordings is tested
end to end by ``src/backend-manager/tests/mcp_digest_test.rs``.
"""

from __future__ import annotations

import json
import re

import pytest

from codetracer.digest import (
    MAX_BUDGET,
    MIN_BUDGET,
    CallFact,
    EventFact,
    Facts,
    FailureFact,
    FocusFact,
    _call_fact,
    _failure_message,
    _frame_index,
    _var_pairs,
    build_digest,
    check_budget,
    estimate_tokens,
    failure_signal,
    focus_from_question,
    is_stack_only,
    parse_focus,
    raising_call,
)
from codetracer.types import Call, Frame, Location, Variable

FAILURE_HINT = "get_failure_path(symptom={'kind':'error'})"


def call(name: str, depth: int, line: int = 1, *, path: str = "/w/app.py", args=(),
         returned=None, kind=None, ticks=None) -> CallFact:
    return CallFact(name, path, line, depth, list(args), returned, ticks, kind)


def orders_facts(failed: bool = True, focus: bool = False) -> Facts:
    """A Python program that loads twelve orders, prints them, totals them and
    divides by zero in ``mean`` (its traceback on stderr)."""
    calls = [call("<module>", 0), call("main", 1, 30, ticks=3),
             call("load_orders", 2, 5, args=[("path", "'orders.csv'")], returned="[12 rows]")]
    calls += [call("parse_order", 3, 9, args=[("row", f"'{i},{i * 5}'")],
                   returned=f"Order(id={i})", ticks=10 + i) for i in range(12)]
    calls += [call("total", 2, 15, args=[("orders", "[12 orders]")], returned="330", ticks=40),
              call("mean", 2, 20, args=[("values", "[]")], ticks=50)]
    stdout = [f"order {i}: {i * 5}" for i in range(12)]
    facts = Facts(language="python", source_files=["/w/app.py"], total_events=13,
                  total_calls=len(calls), calls=calls, stdout_lines=stdout,
                  events=[EventFact("stdout", line) for line in stdout])
    if failed:
        facts.stderr_lines = ["Traceback (most recent call last):",
                              '  File "/w/app.py", line 33, in main',
                              '  File "/w/app.py", line 22, in mean',
                              "ZeroDivisionError: division by zero"]
        facts.events.append(EventFact("stderr", "\n".join(facts.stderr_lines), "/w/app.py", 22, 52))
        facts.failure = FailureFact(
            "ZeroDivisionError: division by zero", "/w/app.py", 22, "mean", 52,
            stack=[("mean", "/w/app.py", 22), ("main", "/w/app.py", 33),
                   ("<module>", "/w/app.py", 40)],
            locals=[("values", "[]"), ("n", "0")], source_line="    return sum(values) / n")
    if focus:
        facts.focus = FocusFact("function", "mean", total=1, entries=[
            {"text": "mean(values=[])", "path": "/w/app.py", "line": 20, "ticks": 50}])
    return facts


def rust_binary_facts(failed: bool = False) -> Facts:
    """A Rust test binary: forty long-named top-level test functions, more
    than the smallest budget can show as a call tree."""
    calls = [call(f"tests::case_{i}_checks_a_long_descriptive_property", 0, 10 + i,
                  path="/w/src/lib.rs") for i in range(40)]
    stdout = [f"test case_{i} ... ok" for i in range(40)]
    facts = Facts(language="rust", source_files=["/w/src/lib.rs"], total_calls=40, calls=calls,
                  stdout_lines=stdout)
    if failed:
        panic = "thread 'tests::case_39' panicked at /w/src/lib.rs:88:5:"
        facts.stderr_lines = [panic, "assertion `left == right` failed"]
        facts.failure = FailureFact(panic, "/w/src/lib.rs", 88,
                                    "tests::case_39_checks_a_long_descriptive_property", 900)
    return facts


def shape(d) -> list[tuple[str, int]]:
    return [(s["name"], s["level"]) for s in d.sections]


# ---------------------------------------------------------------------------
# The budget
# ---------------------------------------------------------------------------


def test_the_budget_is_200_to_8000_tokens_and_1500_by_default():
    assert check_budget(200) == 200
    assert check_budget(8000) == 8000
    for bad in (199, 8001):
        with pytest.raises(ValueError, match="between 200 and 8000"):
            check_budget(bad)
    d = build_digest(orders_facts())
    assert d.budget == 1500
    assert d.text.startswith("# Recording digest — budget 1500 tokens, used ")


def test_a_token_is_four_characters_rounded_up():
    assert [estimate_tokens("x" * n) for n in (0, 1, 4, 5, 8, 9)] == [0, 1, 1, 2, 2, 3]
    d = build_digest(orders_facts(), None, 700)
    assert d.used_tokens == -(-len(d.text) // 4)
    assert d.text.splitlines()[0].endswith(f", used {d.used_tokens}")


def test_a_budget_too_small_for_the_overview_is_refused_and_one_that_fits_it_exactly_is_not():
    # No real overview is this long; it stands in for any recording whose
    # one-line overview alone is bigger than the smallest budget.
    facts = Facts(language="python (CPython 3.12, recorded with the db recorder) " * 15,
                  stdout_lines=["done"])
    with pytest.raises(ValueError, match="too small for this recording's one-line overview") as e:
        build_digest(facts, None, MIN_BUDGET)
    needed = int(re.search(r"\((\d+) tokens\)", str(e.value)).group(1))
    assert needed > MIN_BUDGET
    # The overview needs exactly `needed` tokens: that budget holds it (the
    # header's digits do not change between the two three-digit budgets).
    d = build_digest(facts, None, needed)
    assert d.used_tokens == needed
    assert [s["name"] for s in d.sections] == ["overview"]
    with pytest.raises(ValueError, match="too small"):
        build_digest(facts, None, needed - 1)


@pytest.mark.parametrize("make_facts, question", [
    (orders_facts, None),
    (lambda: rust_binary_facts(failed=True), "why did it fail?"),
])
def test_one_more_token_changes_the_digest_only_when_the_new_digest_uses_it(make_facts, question):
    """Each section is packed at the most detailed level that fits, and a
    level that needs exactly the budget fits. So whenever one more token of
    budget changes what the digest shows (another section, or another level
    of one), the new digest uses every token of its budget. Budgets 200..999
    all have three digits, so the header is the same length throughout."""
    facts = make_facts()
    previous = shape(build_digest(facts, question, MIN_BUDGET))
    changes = 0
    for budget in range(MIN_BUDGET + 1, 1000):
        d = build_digest(facts, question, budget)
        assert d.used_tokens <= budget
        if shape(d) != previous:
            changes += 1
            assert d.used_tokens == budget, (budget, shape(d), previous)
        previous = shape(d)
    assert changes > 3


def test_every_section_appears_on_one_line_before_any_is_detailed():
    # At the smallest budget the failing program's six sections all fit on
    # one line each, so all are shown, even though not all can be detailed.
    d = build_digest(orders_facts(), None, MIN_BUDGET)
    assert [s["name"] for s in d.sections] == [
        "overview", "outcome", "failure", "calls", "output", "hot"]
    assert d.omitted == []
    assert any(s["level"] == 0 for s in d.sections)


# ---------------------------------------------------------------------------
# Ranking: the question's words decide which sections lead
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("question, intent, order", [
    ("why did it crash?", "failure",
     ["overview", "outcome", "failure", "focus", "calls", "output", "hot"]),
    ("which functions are called?", "flow",
     ["overview", "focus", "calls", "hot", "outcome", "output", "failure"]),
    ("what value does n have?", "value",
     ["overview", "focus", "outcome", "calls", "failure", "hot", "output"]),
    # `failure` and `calls` rank the same for an output question; the fixed
    # section order puts the failure first.
    ("what did it print?", "output",
     ["overview", "output", "outcome", "focus", "failure", "calls", "hot"]),
])
def test_each_intent_orders_all_seven_sections(question, intent, order):
    d = build_digest(orders_facts(focus=True), question, MAX_BUDGET)
    assert d.intent == intent
    assert [s["name"] for s in d.sections] == order
    assert [s["name"] for s in json.loads(d.to_json())["sections"]] == order


# ---------------------------------------------------------------------------
# The `next:` line, `omitted` and the two formats
# ---------------------------------------------------------------------------


def test_the_next_line_names_the_follow_up_call_and_what_did_not_fit():
    # A failure: the follow-up call, even when every section fits.
    full = build_digest(orders_facts(), None, MAX_BUDGET)
    assert full.omitted == []
    assert full.text.splitlines()[-1] == "next: " + FAILURE_HINT
    # No failure, but a section that did not fit: it is named.
    small = build_digest(rust_binary_facts(), None, MIN_BUDGET)
    assert small.omitted == [{"name": "calls", "reason": "budget"}]
    assert small.text.splitlines()[-1] == "next: omitted: calls"
    # Neither: no `next:` line at all.
    passing = build_digest(orders_facts(failed=False), None, MAX_BUDGET)
    assert not passing.text.splitlines()[-1].startswith("next:")


def test_a_note_about_the_call_trace_is_passed_on_in_the_next_line():
    note = "this native recording keeps no call tree: the calls shown are the stack"
    facts = orders_facts(failed=False)
    facts.calls_note = note
    d = build_digest(facts, None, MAX_BUDGET)
    assert d.text.splitlines()[-1] == "next: calls: " + note
    assert json.loads(d.to_json())["next"] == ["calls: " + note]
    facts.calls_note = ""
    assert "calls:" not in build_digest(facts, None, MAX_BUDGET).text


def test_a_section_the_recording_has_no_data_for_is_not_reported_as_dropped():
    facts = orders_facts(failed=False)
    facts.calls, facts.total_calls = [], None
    facts.calls_note = "this recording carries no call trace"
    d = build_digest(facts, None, MAX_BUDGET)
    assert [s["name"] for s in d.sections] == ["overview", "outcome", "output"]
    # Calls and their counts are missing from the recording, not cut for
    # space; an absent failure or focus is not news at all.
    assert d.omitted == [{"name": "calls", "reason": "no data in this recording"},
                         {"name": "hot", "reason": "no data in this recording"}]
    assert d.text.splitlines()[-1] == "next: calls: this recording carries no call trace"
    assert json.loads(d.to_json())["omitted"] == []
    # A recording with data for every section omits nothing.
    assert build_digest(orders_facts(focus=True), None, MAX_BUDGET).omitted == []


def test_the_json_digest_has_its_fields_in_order():
    facts = rust_binary_facts(failed=True)
    facts.calls_note = "this native recording keeps no call tree"
    d = build_digest(facts, "why did it fail?", MIN_BUDGET, "json")
    doc = json.loads(d.to_json())
    assert list(doc) == ["budget", "used", "intent", "sections", "omitted", "next"]
    assert doc["budget"] == MIN_BUDGET
    assert doc["used"] == estimate_tokens(d.to_json()) <= MIN_BUDGET
    assert doc["intent"] == d.intent == "failure"
    assert [list(s) for s in doc["sections"]] == [["name", "level", "text"]] * len(doc["sections"])
    assert doc["sections"] == d.sections
    assert all(list(s) == ["name", "level", "text"] for s in d.sections)
    dropped = [o for o in d.omitted if o["reason"] == "budget"]
    assert dropped and doc["omitted"] == dropped
    assert all(list(o) == ["name", "reason"] for o in doc["omitted"])
    assert doc["next"] == [FAILURE_HINT, "calls: this native recording keeps no call tree"]


def test_each_format_carries_the_other_as_its_twin():
    as_text = build_digest(orders_facts(), "why did it crash?", MAX_BUDGET, "text")
    as_json = build_digest(orders_facts(), "why did it crash?", MAX_BUDGET, "json")
    assert as_text.text.startswith("# Recording digest — budget 8000 tokens")
    assert as_json.text == as_text.text
    assert as_text.to_json() == as_json.to_json()
    # A text digest that dropped sections names them in its JSON twin too.
    small = build_digest(rust_binary_facts(failed=True), "why did it fail?", MIN_BUDGET)
    dropped = [o for o in small.omitted if o["reason"] == "budget"]
    assert dropped
    assert json.loads(small.to_json())["omitted"] == dropped
    assert small.text.splitlines()[-1].endswith(
        "omitted: " + ", ".join(o["name"] for o in dropped))


def test_a_format_other_than_text_or_json_is_refused():
    with pytest.raises(ValueError, match="format must be 'text' or 'json'"):
        build_digest(orders_facts(), None, 1500, "markdown")


def test_a_value_is_shown_whole_up_to_80_characters_at_the_most_detailed_level():
    facts = orders_facts()
    fits, too_long = "'" + "a" * 78 + "'", "'" + "b" * 79 + "'"
    facts.failure.locals = [("label", fits), ("title", too_long)]
    d = build_digest(facts, "why did it crash?", MAX_BUDGET)
    assert ("failure", 3) in shape(d)
    assert f"label={fits} " in d.text
    assert f"title={too_long[:79]}…" in d.text


# ---------------------------------------------------------------------------
# Focus
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("focus, parsed", [
    ("function:mean", ("function", "mean")),
    ("function:stats.mean", ("function", "stats.mean")),
    ("line:stats.py:14", ("line", "stats.py:14")),
    ("line:/w/src/stats.py:14", ("line", "/w/src/stats.py:14")),
    ("line:C:\\w\\stats.py:14", ("line", "C:\\w\\stats.py:14")),
    ("variable:n", ("variable", "n")),
    (None, None),
    ("", None),
])
def test_the_three_focus_forms_are_parsed(focus, parsed):
    assert parse_focus(focus) == parsed


def test_a_file_and_line_in_the_question_is_the_focus_only_for_a_recorded_source():
    sources = ["/w/app.py", "/w/stats.py"]
    assert focus_from_question("what happens at app.py:12?", [], sources) == ("line", "app.py:12")
    assert focus_from_question("what happens at report.py:3?", [], sources) is None
    # A recorded name that merely begins with the one asked about is another
    # file: main.c is not main.cpp.
    assert focus_from_question("what happens at src/main.c:10?", [], ["/src/main.cpp"]) is None
    # A recording made on Windows names its sources with backslashes.
    windows = ["C:\\w\\stats.py"]
    assert focus_from_question("what is n at stats.py:14?", [], windows) == ("line", "stats.py:14")


def test_a_function_named_at_the_end_of_a_sentence_is_the_focus():
    names = ["<module>", "main", "summarize", "mean"]
    summarize = focus_from_question("It crashes inside summarize.", names, [])
    assert summarize == ("function", "summarize")
    assert focus_from_question("Look at mean: why is n zero?", names, []) == ("function", "mean")


def test_a_qualified_function_is_named_by_a_last_part_of_three_letters_or_more():
    names = ["main", "stats.sum"]
    assert focus_from_question("is sum wrong?", names, []) == ("function", "stats.sum")
    # A two-letter word of the question is not taken for `Grid::at`.
    assert focus_from_question("why is the value at row 3 wrong?", ["main", "Grid::at"], []) is None


def test_function_names_are_listed_once_in_first_call_order():
    facts = Facts(calls=[call("main", 0), call("parse", 1), call("parse", 1), call("mean", 1),
                         call("main", 1)])
    assert facts.function_names() == ["main", "parse", "mean"]
    assert Facts().function_names() == []


# ---------------------------------------------------------------------------
# An exception seen only in the call trace's return values (raising_call)
# ---------------------------------------------------------------------------


def raised(name: str, depth: int, message: str = "division by zero", kind: str = "Raw") -> CallFact:
    """A call the exception left: its return value is the exception's message."""
    return call(name, depth, returned=message, kind=kind)


def returned(name: str, depth: int, value=None) -> CallFact:
    return call(name, depth, returned=value)


def test_an_uncaught_exception_is_placed_in_the_deepest_call_it_unwound():
    calls = [returned("<module>", 0), raised("main", 1), returned("load", 2, "[3 rows]"),
             raised("summarize", 2), raised("mean", 3)]
    assert raising_call(calls) == 4


def test_an_error_return_unwinds_like_a_raw_one():
    calls = [returned("main", 0), raised("run", 1, "boom", "Error"),
             raised("step", 2, "boom", "Error")]
    assert raising_call(calls) == 2


def test_sibling_calls_are_not_each_other_s_callers():
    # Each `check` raised and the module caught it; neither exception left a
    # caller, so neither is an uncaught one.
    calls = [returned("<module>", 0), raised("check", 1, "bad row"), raised("check", 1, "bad row")]
    assert raising_call(calls) is None


def test_an_exception_raised_while_handling_another_is_placed_where_it_was_raised():
    # main caught read_config's FileNotFoundError and raised a ValueError.
    calls = [raised("<module>", 0, "ValueError: bad config"),
             raised("main", 1, "ValueError: bad config"),
             raised("read_config", 2, "FileNotFoundError: app.toml"),
             raised("open_file", 3, "FileNotFoundError: app.toml")]
    assert raising_call(calls) == 1


def test_an_exception_caught_by_a_caller_that_returned_a_value_is_not_uncaught():
    calls = [returned("<module>", 0), returned("main", 1, "0"), raised("work", 2),
             raised("inner", 3)]
    assert raising_call(calls) is None


@pytest.mark.parametrize("value, raised_in", [
    (None, 2), ("", 2), ("<exit>", 2), ('"<exit>"', 2),
    ("0", None),  # a real value: the exception was caught below it
])
def test_a_top_level_call_that_returned_no_value_does_not_stop_the_chain(value, raised_in):
    calls = [returned("<toplevel>", 0, value), raised("main", 1), raised("mean", 2)]
    assert raising_call(calls) == raised_in


def test_only_a_raw_or_error_return_carries_an_exception():
    # main raised ValueError(describe(row)): describe returned the message
    # text as an ordinary value, it did not raise it.
    calls = [raised("<module>", 0, "bad row 3"), raised("main", 1, "bad row 3"),
             returned("describe", 2, "bad row 3")]
    assert raising_call(calls) == 1


# ---------------------------------------------------------------------------
# Call facts and frame values
# ---------------------------------------------------------------------------


def test_a_recorded_call_becomes_a_call_fact():
    rust = Call(function_name="main::parse_row::h0123456789abcdef",
                location=Location("/w/src/main.rs", 9),
                arguments=[Variable("row", '"3,15"'), Variable("__self__", "0x1")],
                return_value=Variable("return", "Ok(15)"), depth=2, ticks=77)
    assert _call_fact(rust) == CallFact("main::parse_row", "/w/src/main.rs", 9, 2,
                                        [("row", '"3,15"')], "Ok(15)", 77, None)
    # Not returned (yet), at no known line, at the top: nothing is invented.
    top = Call(function_name="<module>", location=Location("/w/app.py", 0))
    assert _call_fact(top) == CallFact("<module>", "/w/app.py", 0, 0, [], None, None, None)
    # An exception unwinding through a call keeps its kind.
    unwound = Call(function_name="mean", location=Location("/w/stats.py", 10), depth=3,
                   return_value=Variable("return", "division by zero", type_name="Raw"))
    fact = _call_fact(unwound)
    assert (fact.returned, fact.returned_kind) == ("division by zero", "Raw")


def test_frame_values_leave_out_what_a_frame_sees_of_its_module():
    variables = [
        Variable("__name__", "'__main__'"),
        Variable("__builtins__", "{'print': <built-in function print>}"),
        Variable("json", "<module 'json' from '/usr/lib/python3.12/json/__init__.py'>"),
        Variable("mean", "<function mean at 0x7f3a2c>"),
        Variable("Order", "<class '__main__.Order'>"),
        Variable("handlers", "[<function on_row at 0x7f3a2d>]"),
        Variable("loaded", "(<module 'csv' from '/usr/lib/python3.12/csv.py'>, True)"),
        Variable("__total", "12"),
        Variable("total__", "3"),
        Variable("n", "0"),
    ]
    # Only a name wrapped in double underscores on both sides is a dunder.
    assert _var_pairs(variables) == [("__total", "12"), ("total__", "3"), ("n", "0")]


def test_frame_values_stop_at_the_limit():
    many = [Variable(f"v{i}", str(i)) for i in range(10)]
    assert _var_pairs(many, limit=3) == [("v0", "0"), ("v1", "1"), ("v2", "2")]
    # Left-out names do not count towards it.
    assert _var_pairs([Variable("__name__", "'m'")] + many, limit=2) == [("v0", "0"), ("v1", "1")]


# ---------------------------------------------------------------------------
# The failure signal and its message
# ---------------------------------------------------------------------------


def test_an_error_event_is_the_failure_before_any_stderr_write():
    out = EventFact("stdout", "order 1: 5\n")
    warning = EventFact("stderr", "warning: 3 rows skipped\n")
    stderr = EventFact("stderr", "Error: config file not found\n")
    error = EventFact("error", "division by zero")
    exception = EventFact("exception", "boom")
    assert failure_signal(Facts(events=[out, stderr, error])) is error
    assert failure_signal(Facts(events=[out, exception])) is exception
    # No error event: the first stderr write that carries a failure marker.
    assert failure_signal(Facts(events=[out, warning, stderr])) is stderr
    assert failure_signal(Facts(events=[out, warning])) is None


def test_only_a_native_recording_s_call_chain_is_a_stack():
    chain = [call("main", 0), call("run", 1)]
    assert is_stack_only(chain, "c") is True
    assert is_stack_only(chain, "python") is False
    assert is_stack_only([], "c") is False


def test_an_error_event_s_message_is_its_own_last_line():
    error = EventFact("error", "Traceback (most recent call last):\n  File \"/w/app.py\", line 22\n"
                               "ZeroDivisionError: division by zero\n\n")
    # A marked stderr line that is not this failure's.
    facts = Facts(stderr_lines=["Warning: Exception ignored in atexit callback"])
    assert _failure_message(facts, error) == "ZeroDivisionError: division by zero"
    assert _failure_message(facts, EventFact("exception", "  boom  ")) == "boom"
    assert _failure_message(facts, EventFact("error", "")) == "error"


def test_a_stderr_failure_s_message_is_the_stream_s_last_marked_line():
    # Python writes a traceback a line at a time: the write that carries the
    # first marker is the header, and the exception is named at the end.
    lines = ["Traceback (most recent call last):",
             '  File "/w/app.py", line 22, in mean',
             "    return total / n",
             "ZeroDivisionError: division by zero",
             ""]
    header = EventFact("stderr", lines[0] + "\n")
    facts = Facts(events=[EventFact("stderr", ln + "\n") for ln in lines], stderr_lines=lines)
    assert failure_signal(facts) == header
    assert _failure_message(facts, header) == "ZeroDivisionError: division by zero"


def test_the_frame_standing_at_a_named_line_is_found_by_file_and_line():
    frames = [Frame("failedAssertImpl", Location("/lib/std/assertions.nim", 45)),
              Frame("raiseAssert", Location("/lib/std/assertions.nim", 40)),
              Frame("main::mean(seq[float])", Location("/w/main.nim", 45)),
              Frame("main::summarize(seq[string])", Location("/w/main.nim", 30))]
    # The runtime frame on line 45 of another file is not main.nim:45.
    assert _frame_index(frames, "/w/main.nim", 45) == 2
    assert _frame_index(frames, "main.nim", 45) == 2
    assert _frame_index(frames, "/w/main.nim", 46) is None
