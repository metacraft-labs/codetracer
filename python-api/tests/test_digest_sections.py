"""Unit tests for the recording digest's section renderers and formatters.

``build_digest`` (tested in ``test_digest.py``) renders every section at four
levels of detail, 0 to 3, and packs the most detailed level that fits the
budget; a level that renders ``None`` has nothing to add and is never chosen.
These tests call each renderer directly on small hand-made facts and pin the
text an agent reads at each level, in the format that the
``get_recording_digest`` section of ``docs/book/src/reference/mcp-tools.md``
documents:

* ``overview``: one line with the language, the counts and whether the
  program failed, then the entry call and the source files;
* ``outcome``: how the program ended, then the last stderr lines;
* ``failure``: where it failed, then the failing line and the stack,
  outermost first like a traceback and ending at the failing frame, then the
  failing frame's locals;
* ``calls``: the call tree in pre-order, consecutive calls of one function
  collapsed to ``name ×N`` and a long run of sibling calls cut to its first
  and last ones;
* ``hot``: the most-called functions by count, then by name, with the first
  call's arguments and return;
* ``focus`` and ``output``: the focus target's hits and the program's stdout.

Wherever a level leaves something out it says how much (``(+N more)``,
``… N more``, ``… N lines``, ``… N calls``, ``… N more rows``); the tests
check that the count is exactly what was left out, and that no count is
shown when nothing was.
"""

from __future__ import annotations

import dataclasses

import pytest

from codetracer.digest import (
    VALUE_LIMIT,
    CallFact,
    Facts,
    FailureFact,
    FocusFact,
    anchor,
    call_signature,
    elide,
    render_calls,
    render_failure,
    render_focus,
    render_hot,
    render_outcome,
    render_output,
    render_overview,
    short_path,
)

LEVELS = (0, 1, 2, 3)


# ---------------------------------------------------------------------------
# Formatters
# ---------------------------------------------------------------------------


def test_elide_collapses_whitespace_and_cuts_a_long_value_to_the_limit():
    assert elide("total  =\n\t0") == "total = 0"
    # A value exactly at the limit is shown whole; a longer one is cut to the
    # limit's length, the ellipsis included.
    assert elide("x" * VALUE_LIMIT) == "x" * VALUE_LIMIT
    assert elide("x" * (VALUE_LIMIT + 1)) == "x" * (VALUE_LIMIT - 1) + "…"
    assert elide("abcdefgh", 5) == "abcd…"
    assert elide(1234567, 4) == "123…"


def test_short_path_keeps_the_last_two_path_components():
    assert short_path("/home/me/proj/py/stats.py") == "py/stats.py"
    assert short_path("/w/py/stats.py") == "py/stats.py"
    assert short_path("C:\\proj\\src\\main.rs") == "src/main.rs"
    # A path that is already that short is kept as it is written.
    assert short_path("py/stats.py") == "py/stats.py"
    assert short_path("stats.py") == "stats.py"


def test_an_anchor_names_only_what_is_known():
    assert anchor("/w/py/stats.py", 14, 1176, "mean") == "py/stats.py:14 in mean (ticks=1176)"
    # Line 0 means that no line is known: the file is named without one.
    assert anchor("/w/py/stats.py") == "py/stats.py"
    assert anchor("/w/py/stats.py", ticks=0) == "py/stats.py (ticks=0)"
    assert anchor(function="mean") == "in mean"
    assert anchor() == ""


def test_a_call_signature_shows_up_to_six_arguments_and_the_return_value():
    mean = CallFact("mean", args=[("values", "[1, 2]")], returned="1.5")
    assert call_signature(mean, 60) == "mean(values=[1, 2]) → 1.5"
    # No recorded return value, no arrow.
    assert call_signature(CallFact("mean", args=[("values", "[]")]), 60) == "mean(values=[])"
    six = [(name, str(i)) for i, name in enumerate("abcdef")]
    assert call_signature(CallFact("f", args=six), 60) == "f(a=0, b=1, c=2, d=3, e=4, f=5)"
    seven = six + [("g", "6")]
    assert call_signature(CallFact("f", args=seven), 60) == "f(a=0, b=1, c=2, d=3, e=4, f=5, …)"


def test_a_call_signature_cuts_each_value_at_the_limit_it_is_given():
    load = CallFact("load", args=[("path", "'" + "d" * 50 + "'")], returned="b" * 50)
    assert call_signature(load, 30) == "load(path='" + "d" * 28 + "…) → " + "b" * 29 + "…"


# ---------------------------------------------------------------------------
# overview
# ---------------------------------------------------------------------------


def test_the_overview_line_counts_files_calls_and_events_and_says_whether_it_failed():
    # The first line of the documented example.
    failed = Facts(language="python", source_files=["/w/py/main.py"], total_calls=14,
                   total_events=113, failure=FailureFact("division by zero"))
    assert render_overview(failed, 0) == (
        "overview: python · 1 source file · 14 calls · 113 events · failed")
    two = Facts(language="python", source_files=["/w/py/main.py", "/w/py/stats.py"],
                total_calls=14, total_events=113)
    assert render_overview(two, 0) == (
        "overview: python · 2 source files · 14 calls · 113 events · no failure signal")
    # Zero is a count; a count the recording could not give is left out.
    assert render_overview(Facts(language="c", total_calls=0, total_events=0), 0) == (
        "overview: c · 0 calls · 0 events · no failure signal")
    assert render_overview(Facts(), 0) == "overview: unknown language · no failure signal"


def test_the_overview_adds_the_entry_call_at_level_1_and_the_files_at_level_2():
    f = Facts(language="python", source_files=["/w/py/main.py", "/w/py/stats.py"],
              total_calls=3,
              calls=[CallFact("<module>", "/w/py/main.py", 1, 0),
                     CallFact("main", "/w/py/main.py", 47, 1),
                     CallFact("summarize", "/w/py/stats.py", 32, 2)])
    line = "overview: python · 2 source files · 3 calls · no failure signal"
    entry = "  entry: <module> py/main.py:1"  # the first call recorded
    files = "  files: py/main.py, py/stats.py"
    assert render_overview(f, 0) == line
    assert render_overview(f, 1) == "\n".join([line, entry])
    assert render_overview(f, 2) == "\n".join([line, entry, files])
    # Level 2 already says everything: there is no level 3 to choose.
    assert render_overview(f, 3) is None


def test_the_overview_shows_no_entry_or_files_that_the_recording_lacks():
    assert render_overview(Facts(language="python"), 2) == "overview: python · no failure signal"
    # An entry call without a location is named alone, with no trailing space.
    f = Facts(language="python", calls=[CallFact("main")])
    assert render_overview(f, 2) == "overview: python · no failure signal\n  entry: main"


def test_the_overview_lists_eight_files_and_counts_the_rest():
    def files_line(n: int) -> str:
        f = Facts(language="python", source_files=[f"/w/py/m{i}.py" for i in range(n)])
        return render_overview(f, 2).splitlines()[-1]

    eight = "  files: " + ", ".join(f"py/m{i}.py" for i in range(8))
    assert files_line(8) == eight
    assert files_line(9) == eight + " (+1 more)"
    assert files_line(12) == eight + " (+4 more)"


# ---------------------------------------------------------------------------
# outcome
# ---------------------------------------------------------------------------


def test_the_outcome_line_says_how_the_program_ended():
    failed = Facts(failure=FailureFact("ZeroDivisionError: division by zero"))
    assert render_outcome(failed, 0) == "outcome: FAILED — ZeroDivisionError: division by zero"
    warned = Facts(stderr_lines=["warning: deprecated", "warning: slow"])
    assert render_outcome(warned, 0) == "outcome: completed; 2 stderr line(s), no failure marker"
    assert render_outcome(Facts(), 0) == "outcome: completed; no error event and no stderr output"


@pytest.mark.parametrize("level, tail", [(1, 2), (2, 6), (3, 15)])
def test_the_outcome_quotes_the_last_stderr_lines_and_says_of_how_many(level, tail):
    stderr = [f"warning {i}" for i in range(40)]
    assert render_outcome(Facts(stderr_lines=stderr), level).splitlines() == (
        ["outcome: completed; 40 stderr line(s), no failure marker",
         f"  stderr (last {tail} of 40 lines):"]
        + [f"    warning {i}" for i in range(40 - tail, 40)])


def test_a_short_stderr_is_quoted_whole():
    f = Facts(failure=FailureFact("AssertionError"),
              stderr_lines=["Traceback (most recent call last):", "AssertionError"])
    assert render_outcome(f, 3) == ("outcome: FAILED — AssertionError\n"
                                    "  stderr (last 2 of 2 lines):\n"
                                    "    Traceback (most recent call last):\n"
                                    "    AssertionError")


def test_without_stderr_the_outcome_has_nothing_to_add_past_level_1():
    f = Facts(failure=FailureFact("boom"))
    assert render_outcome(f, 1) == "outcome: FAILED — boom"
    assert render_outcome(f, 2) is None
    assert render_outcome(f, 3) is None


def test_the_outcome_cuts_the_message_and_each_stderr_line_at_120_characters():
    f = Facts(failure=FailureFact("E" * 200), stderr_lines=["s" * 120, "t" * 121])
    assert render_outcome(f, 1).splitlines() == [
        "outcome: FAILED — " + "E" * 119 + "…",
        "  stderr (last 2 of 2 lines):",
        "    " + "s" * 120,
        "    " + "t" * 119 + "…"]


# ---------------------------------------------------------------------------
# failure
# ---------------------------------------------------------------------------


def _failure(**changes) -> FailureFact:
    """A ZeroDivisionError in ``mean``, called by ``summarize``, called by ``main``."""
    fl = FailureFact(
        message="ZeroDivisionError: division by zero",
        path="/w/py/stats.py", line=14, function="mean", ticks=1176,
        # Innermost first, as the trace reports the stack.
        stack=[("mean", "/w/py/stats.py", 14), ("summarize", "/w/py/stats.py", 30),
               ("main", "/w/py/app.py", 22)],
        locals=[("values", "[]"), ("total", "0"), ("n", "0")],
        source_line="    return total / n")
    return dataclasses.replace(fl, **changes)


def test_the_failure_adds_its_line_and_stack_at_level_1_and_its_locals_at_level_2():
    f = Facts(failure=_failure())
    head = "failure @ py/stats.py:14 in mean (ticks=1176)"
    line = "  line: return total / n"
    # Outermost first, like a traceback, ending at the failing frame.
    stack = "  stack: main (py/app.py:22) > summarize (py/stats.py:30) > mean (py/stats.py:14)"
    local_values = "  locals: values=[] total=0 n=0"
    assert render_failure(f, 0) == head
    assert render_failure(f, 1) == "\n".join([head, line, stack])
    assert render_failure(f, 2) == "\n".join([head, line, stack, local_values])
    assert render_failure(f, 3) == "\n".join([head, line, stack, local_values])


def test_a_failure_known_only_by_its_location_is_still_shown():
    # The location a traceback named, when the trace could not show its stack.
    fl = FailureFact("AssertionError", path="/w/py/app.py", line=3, function="main")
    assert [render_failure(Facts(failure=fl), lv) for lv in LEVELS] == (
        ["failure @ py/app.py:3 in main"] * 4)


def test_there_is_no_failure_section_without_a_located_failure():
    unplaced = Facts(failure=FailureFact("Error: something went wrong"))
    for lv in LEVELS:
        assert render_failure(Facts(), lv) is None
        assert render_failure(unplaced, lv) is None


def test_a_frame_without_source_is_named_without_a_location():
    fl = FailureFact("Assertion `n > 0' failed.", path="/w/c/main.c", line=26, function="mean",
                     stack=[("mean", "/w/c/main.c", 26), ("main", "/w/c/main.c", 40),
                            ("__libc_start_call_main", "", 0)])
    assert render_failure(Facts(failure=fl), 1).splitlines()[-1] == (
        "  stack: __libc_start_call_main > main (c/main.c:40) > mean (c/main.c:26)")


@pytest.mark.parametrize("level, kept", [(1, 4), (2, 8), (3, 16)])
def test_a_deep_stack_keeps_the_frames_nearest_the_failure(level, kept):
    # f0 failed; f1 called it, f2 called f1, and so on (innermost first).
    stack = [(f"f{i}", "/w/py/deep.py", 100 - i) for i in range(20)]
    fl = FailureFact("RecursionError", path="/w/py/deep.py", line=100, function="f0",
                     stack=stack)
    assert render_failure(Facts(failure=fl), level).splitlines()[-1] == "  stack: " + " > ".join(
        f"f{i} (py/deep.py:{100 - i})" for i in reversed(range(kept)))


@pytest.mark.parametrize("level, shown", [(2, 8), (3, 20)])
def test_the_locals_line_counts_the_locals_it_leaves_out(level, shown):
    fl = _failure(locals=[(f"v{i}", str(i)) for i in range(25)])
    assert render_failure(Facts(failure=fl), level).splitlines()[-1] == (
        "  locals: " + " ".join(f"v{i}={i}" for i in range(shown)) + f" (+{25 - shown} more)")


def test_the_failing_line_is_stripped_and_cut_at_100_characters():
    fl = _failure(source_line="        assert " + "x" * 200)
    assert render_failure(Facts(failure=fl), 1).splitlines()[1] == (
        "  line: assert " + "x" * 92 + "…")


# ---------------------------------------------------------------------------
# calls
# ---------------------------------------------------------------------------


def _program_calls() -> list[CallFact]:
    """``main`` loads three lines, summarizes (``mean`` twice, each summing a
    total) and reports."""
    return [CallFact("main", "/w/py/app.py", 20, 0),
            CallFact("load", "/w/py/app.py", 5, 1),
            *(CallFact("read_line", "/w/py/io.py", 3, 2) for _ in range(3)),
            CallFact("summarize", "/w/py/stats.py", 28, 1),
            CallFact("mean", "/w/py/stats.py", 10, 2), CallFact("total", "/w/py/stats.py", 4, 3),
            CallFact("mean", "/w/py/stats.py", 10, 2), CallFact("total", "/w/py/stats.py", 4, 3),
            CallFact("report", "/w/py/app.py", 40, 1)]


def test_the_call_tree_is_shown_in_preorder_down_to_each_level_s_depth():
    f = Facts(calls=_program_calls())
    assert render_calls(f, 0) == "calls (preorder, depth < 1):\n  main  py/app.py:20"
    assert render_calls(f, 1).splitlines() == [
        "calls (preorder, depth < 2):",
        "  main  py/app.py:20",
        "    load  py/app.py:5",
        "    summarize  py/stats.py:28",
        "    report  py/app.py:40"]
    # Consecutive calls of one function collapse to one row, `name ×N`, when
    # nothing is shown between them: at level 2 the two `mean` calls are
    # neighbours once their `total` calls are below the depth shown, and at
    # level 3 each keeps its own.
    assert render_calls(f, 2).splitlines() == [
        "calls (preorder, depth < 3):",
        "  main  py/app.py:20",
        "    load  py/app.py:5",
        "      read_line ×3  py/io.py:3",
        "    summarize  py/stats.py:28",
        "      mean ×2  py/stats.py:10",
        "    report  py/app.py:40"]
    assert render_calls(f, 3).splitlines() == [
        "calls (preorder, depth < 6):",
        "  main  py/app.py:20",
        "    load  py/app.py:5",
        "      read_line ×3  py/io.py:3",
        "    summarize  py/stats.py:28",
        "      mean  py/stats.py:10",
        "        total  py/stats.py:4",
        "      mean  py/stats.py:10",
        "        total  py/stats.py:4",
        "    report  py/app.py:40"]


def test_a_call_trace_that_starts_below_the_top_is_indented_from_its_shallowest_call():
    # A native recording's calls can be the stack at its start, beginning at
    # the depth of the outermost frame the replay saw rather than at 0.
    chain = [CallFact("main", "/w/c/main.c", 30, 3), CallFact("summarize", "/w/c/main.c", 20, 4),
             CallFact("mean", "/w/c/main.c", 10, 5)]
    assert render_calls(Facts(calls=chain), 1).splitlines() == [
        "calls (preorder, depth < 2):", "  main  c/main.c:30", "    summarize  c/main.c:20"]


def test_a_recording_without_calls_has_no_calls_or_hot_section():
    for lv in LEVELS:
        assert render_calls(Facts(), lv) is None
        assert render_hot(Facts(), lv) is None


#: A top-level loop that alternates two calls, so that no two neighbours collapse.
_LOOP = ["parse", "check"] * 6
_LOOP_LINE = {"parse": 9, "check": 12}


def _loop(names: list[str]) -> Facts:
    return Facts(calls=[CallFact(n, "/w/py/app.py", _LOOP_LINE[n], 0) for n in names])


def _loop_row(name: str) -> str:
    return f"  {name}  py/app.py:{_LOOP_LINE[name]}"


@pytest.mark.parametrize("level, first, between, last", [
    (0, 2, "… 9 calls: parse ×5, check ×4", 1),
    (1, 3, "… 7 calls: check ×4, parse ×3", 2),
    (2, 4, "… 5 calls: parse ×3, check ×2", 3),
    (3, 6, "… 2 calls: parse ×1, check ×1", 4),
])
def test_a_long_run_of_sibling_calls_shows_its_first_and_last_and_counts_each_function_between(
        level, first, between, last):
    # The calls between are counted per function, most called first.
    assert render_calls(_loop(_LOOP), level).splitlines()[1:] == (
        [_loop_row(n) for n in _LOOP[:first]] + ["  " + between]
        + [_loop_row(n) for n in _LOOP[len(_LOOP) - last:]])


@pytest.mark.parametrize("level, fits", [(0, 4), (1, 6), (2, 8), (3, 11)])
def test_a_single_call_between_the_first_and_last_ones_is_shown_not_counted(level, fits):
    # Counting one call would not make the tree any shorter.
    assert render_calls(_loop(_LOOP[:fits]), level).splitlines()[1:] == (
        [_loop_row(n) for n in _LOOP[:fits]])


def test_the_count_between_counts_calls_not_rows():
    # Each `parse ×2` row stands for two calls.
    assert render_calls(_loop(["parse", "parse", "check"] * 4), 0).splitlines()[1:] == [
        "  parse ×2  py/app.py:9",
        "  check  py/app.py:12",
        "  … 8 calls: parse ×6, check ×2",
        "  check  py/app.py:12"]


def test_the_first_and_last_calls_of_a_counted_run_keep_their_own_calls():
    calls = [CallFact("main", "/w/py/app.py", 1, 0)]
    for _ in range(10):
        calls += [CallFact("process", "/w/py/app.py", 12, 1),
                  CallFact("validate", "/w/py/app.py", 30, 2)]
    pair = ["    process  py/app.py:12", "      validate  py/app.py:30"]
    assert render_calls(Facts(calls=calls), 2).splitlines() == (
        ["calls (preorder, depth < 3):", "  main  py/app.py:1"]
        + pair * 4 + ["    … 3 calls: process ×3"] + pair * 3)


@pytest.mark.parametrize("level, limit, steps", [(1, 16, 3), (2, 32, 7), (3, 60, 9)])
def test_a_call_tree_longer_than_the_level_allows_counts_the_rows_it_leaves_out(
        level, limit, steps):
    # Tasks of `steps` calls each: few enough siblings at every depth that
    # none is counted, so every row is a call and `limit` rows fill the level.
    def tasks(n: int) -> Facts:
        calls = []
        for t in range(n):
            calls.append(CallFact(f"task{t}", depth=0))
            calls += [CallFact(f"step{s}", depth=1) for s in range(steps)]
        return Facts(calls=calls)

    fits = limit // (1 + steps)
    full = render_calls(tasks(fits), level).splitlines()
    assert len(full) == 1 + limit
    assert full[-1] == f"    step{steps - 1}"  # the last call, with no count after it
    # One task more: its rows are counted, not shown.
    assert render_calls(tasks(fits + 1), level).splitlines() == (
        full + [f"  … {1 + steps} more rows"])


# ---------------------------------------------------------------------------
# hot
# ---------------------------------------------------------------------------


def _hot_facts() -> Facts:
    """``parse_row`` runs five times, ``mean`` and ``log`` twice each (``mean``
    first), and the rest once."""
    calls = [CallFact("<module>", "/w/py/app.py", 1, 0),
             CallFact("main", "/w/py/app.py", 18, 1),
             CallFact("load_rows", "/w/py/app.py", 5, 2, [("path", "'rows.csv'")], "[5 rows]")]
    calls += [CallFact("parse_row", "/w/py/app.py", 9, 3, [("row", f"'k{i},{i}'")],
                       f"('k{i}', {i})") for i in range(5)]
    calls += [CallFact("summarize", "/w/py/stats.py", 28, 2, [("groups", "[[1, 2], []]")]),
              CallFact("mean", "/w/py/stats.py", 10, 3, [("values", "[1, 2]")], "1.5"),
              CallFact("log", "/w/py/app.py", 3, 3, [("msg", "'mean ok'")], "None"),
              CallFact("mean", "/w/py/stats.py", 10, 3, [("values", "[]")]),
              CallFact("log", "/w/py/app.py", 3, 3, [("msg", "'mean failed'")], "None")]
    return Facts(calls=calls)


def test_hot_ranks_functions_by_call_count_then_by_name():
    f = _hot_facts()
    assert render_hot(f, 0) == "hot: parse_row ×5 · log ×2 · mean ×2"
    assert render_hot(f, 1) == (
        "hot: parse_row ×5 · log ×2 · mean ×2 · <module> ×1 · load_rows ×1 · main ×1")


@pytest.mark.parametrize("level", [2, 3])
def test_hot_shows_each_function_s_first_call_with_its_arguments_and_return(level):
    assert render_hot(_hot_facts(), level).splitlines() == [
        "hot (calls by count, first call's arguments):",
        "  ×5 parse_row(row='k0,0') → ('k0', 0)",
        "  ×2 log(msg='mean ok') → None",
        "  ×2 mean(values=[1, 2]) → 1.5",
        "  ×1 <module>()",
        "  ×1 load_rows(path='rows.csv') → [5 rows]",
        "  ×1 main()",
        "  ×1 summarize(groups=[[1, 2], []])"]


@pytest.mark.parametrize("level, shown", [(0, 3), (1, 6), (2, 10), (3, 20)])
def test_hot_names_more_functions_at_each_level(level, shown):
    # f00 is called 25 times, f01 24 times, ..., f24 once.
    calls = [CallFact(f"f{i:02d}") for i in range(25) for _ in range(25 - i)]
    text = render_hot(Facts(calls=calls), level)
    if level < 2:
        assert text == "hot: " + " · ".join(f"f{i:02d} ×{25 - i}" for i in range(shown))
    else:
        assert text.splitlines() == (["hot (calls by count, first call's arguments):"]
                                     + [f"  ×{25 - i} f{i:02d}()" for i in range(shown)])


# ---------------------------------------------------------------------------
# focus
# ---------------------------------------------------------------------------


def _hits(n: int) -> Facts:
    """A ``function:parse_row`` focus with ``n`` recorded calls."""
    entries = [{"text": f"parse_row(row='k{i}') → {i}", "path": "/w/py/app.py", "line": 9,
                "ticks": 40 + 7 * i} for i in range(n)]
    return Facts(focus=FocusFact("function", "parse_row", entries, total=n))


def _hit(i: int) -> str:
    return f"  parse_row(row='k{i}') → {i}  @ py/app.py:9 (ticks={40 + 7 * i})"


def test_the_focus_line_names_the_target_and_counts_its_hits():
    assert render_focus(_hits(20), 0) == "focus function parse_row: 20 hits"
    assert render_focus(_hits(1), 0) == "focus function parse_row: 1 hit"
    # With neither hits nor a note there is still a count to read.
    assert render_focus(Facts(focus=FocusFact("variable", "n")), 3) == "focus variable n: 0 hits"
    assert all(render_focus(Facts(), lv) is None for lv in LEVELS)


def test_a_focus_with_nothing_to_show_says_why_at_every_level():
    fo = FocusFact("line", "stats.py:99", note="line never reached")
    assert [render_focus(Facts(focus=fo), lv) for lv in LEVELS] == (
        ["focus line stats.py:99: line never reached"] * 4)


@pytest.mark.parametrize("level, first, last", [(1, 3, 0), (2, 6, 2), (3, 12, 4)])
def test_the_focus_lists_its_first_and_last_hits_and_counts_those_between(level, first, last):
    assert render_focus(_hits(20), level).splitlines() == (
        ["focus function parse_row: 20 hits"] + [_hit(i) for i in range(first)]
        + [f"  … {20 - first - last} more"] + [_hit(i) for i in range(20 - last, 20)])


@pytest.mark.parametrize("level, fits", [(1, 3), (2, 8), (3, 16)])
def test_a_focus_whose_hits_all_fit_lists_them_with_no_count(level, fits):
    assert render_focus(_hits(fits), level).splitlines() == (
        [f"focus function parse_row: {fits} hits"] + [_hit(i) for i in range(fits)])


def test_a_focus_hit_is_anchored_by_the_fields_it_has():
    entries = [{"text": "n=0"},
               {"text": "n=1", "path": "/w/py/stats.py"},
               {"text": "n=2", "path": "/w/py/stats.py", "line": 14},
               {"text": "n=3", "path": "/w/py/stats.py", "line": 14, "ticks": 1176},
               {"text": "n=4", "ticks": 1200}]
    fo = FocusFact("variable", "n", entries, total=5)
    assert render_focus(Facts(focus=fo), 3).splitlines()[1:] == [
        "  n=0",
        "  n=1  @ py/stats.py",
        "  n=2  @ py/stats.py:14",
        "  n=3  @ py/stats.py:14 (ticks=1176)",
        "  n=4  @ (ticks=1200)"]


def test_a_focus_hit_is_cut_at_80_characters_below_level_3_and_at_160_at_it():
    fo = FocusFact("function", "f", [{"text": "a" * 100}, {"text": "b" * 200}], total=2)
    for level in (1, 2):
        assert render_focus(Facts(focus=fo), level).splitlines()[1:] == [
            "  " + "a" * 79 + "…", "  " + "b" * 79 + "…"]
    assert render_focus(Facts(focus=fo), 3).splitlines()[1:] == [
        "  " + "a" * 100, "  " + "b" * 159 + "…"]


# ---------------------------------------------------------------------------
# output
# ---------------------------------------------------------------------------


def test_without_stdout_the_output_section_says_so_only_at_level_0():
    assert render_output(Facts(), 0) == "output: no stdout"
    assert [render_output(Facts(), lv) for lv in (1, 2, 3)] == [None, None, None]


def test_a_single_line_of_output_is_shown_whole():
    assert render_output(Facts(stdout_lines=["hello"]), 0) == "output (stdout, 1 line):\n  hello"


@pytest.mark.parametrize("level, fits", [(0, 1), (1, 3), (2, 8), (3, 25)])
def test_output_that_fits_the_level_is_shown_with_no_count(level, fits):
    lines = [f"row {i} ok" for i in range(fits)]
    assert render_output(Facts(stdout_lines=lines), level).splitlines() == (
        [f"output (stdout, {fits} line{'s' if fits != 1 else ''}):"]
        + [f"  row {i} ok" for i in range(fits)])


@pytest.mark.parametrize("level, first, last", [(0, 0, 1), (1, 0, 3), (2, 3, 5), (3, 10, 15)])
def test_the_output_shows_its_first_and_last_lines_and_counts_those_between(level, first, last):
    lines = [f"row {i} ok" for i in range(40)]
    assert render_output(Facts(stdout_lines=lines), level).splitlines() == (
        ["output (stdout, 40 lines):"] + [f"  row {i} ok" for i in range(first)]
        + [f"  … {40 - first - last} lines"] + [f"  row {i} ok" for i in range(40 - last, 40)])


def test_an_output_line_is_cut_at_120_characters():
    text = render_output(Facts(stdout_lines=["o" * 120, "p" * 121]), 3)
    assert text.splitlines()[1:] == ["  " + "o" * 120, "  " + "p" * 119 + "…"]
