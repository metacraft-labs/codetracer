"""How Failure Path reports what it found: the text and JSON renderings of a
path, fitting them into a token budget, the order of the root candidates,
and the small readers the walk relies on (failure locations in an error
message, recorded-source matching, identifiers and called names on a source
line, values that are code).

All of these are pure functions of plain data, so the tests build ``Hop`` and
``FailurePath`` values and strings directly. The contracts come from the
``get_failure_path`` section of ``docs/book/src/reference/mcp-tools.md`` (hop
kinds, root candidates "most likely first", the JSON fields, ``max_hops`` 1 to
40 with default 12, ``budget_tokens`` as for the digest) and from the module's
docstrings and comments. ``tests/test_failure_path.py`` covers the first cases
of the same functions; the walk over a recording is tested end to end through
the MCP server in ``src/backend-manager/tests/mcp_digest_test.rs``.
"""

from __future__ import annotations

import inspect
import json

import pytest

from codetracer.digest import estimate_tokens
from codetracer.failure_path import (
    MAX_MAX_HOPS,
    FailurePath,
    Hop,
    _is_code_value,
    called_names,
    failure_locations,
    failure_path,
    fit_to_budget,
    identifiers,
    match_source,
    program_failure_location,
    rank_roots,
    render_json,
    render_text,
)
from codetracer.trace import Trace


def cut(text: str, limit: int) -> str:
    """What the renderings show of a one-line text longer than ``limit``
    characters: its first ``limit - 1`` characters and an ellipsis."""
    assert len(text) > limit
    return text[: limit - 1] + "…"


# ---------------------------------------------------------------------------
# max_hops
# ---------------------------------------------------------------------------


def test_max_hops_defaults_to_12_and_goes_up_to_40_as_documented():
    # The MCP tool checks max_hops against its own copy of these numbers
    # before the Python program runs, and Trace.failure_path spells the
    # default out; the module's must agree with both.
    assert inspect.signature(failure_path).parameters["max_hops"].default == 12
    assert inspect.signature(Trace.failure_path).parameters["max_hops"].default == 12
    assert MAX_MAX_HOPS == 40


# ---------------------------------------------------------------------------
# Hop.to_dict
# ---------------------------------------------------------------------------


def test_a_hop_s_json_uses_the_wire_names_and_rounds_confidence_to_two_places():
    hop = Hop(3, "data", "/w/stats.py", 28, "mean", "n = len(values)", "n ← len(values)", 0.876,
              origin_kind="functionCall", variable="n", value="0", ticks=70, step_id=69)
    assert hop.to_dict() == {
        "index": 3, "kind": "data", "path": "/w/stats.py", "line": 28, "function": "mean",
        "sourceText": "n = len(values)", "because": "n ← len(values)", "confidence": 0.88,
        "originKind": "functionCall", "variable": "n", "value": "0", "ticks": 70, "stepId": 69,
    }


def test_a_hop_leaves_out_the_optional_fields_it_does_not_have():
    # A hop built from its index and kind alone has no location yet (line 0,
    # the digest's spelling of an unknown line) and is certain; it has no
    # origin kind, variable, value, moment or step, so none is written.
    assert Hop(4, "call").to_dict() == {
        "index": 4, "kind": "call", "path": "", "line": 0, "function": "",
        "sourceText": "", "because": "", "confidence": 1.0,
    }
    # Only None is left out: a first moment (ticks 0) or an empty value is kept.
    d = Hop(0, "symptom", "/w/a.py", 3, value="", ticks=0, step_id=0).to_dict()
    assert (d["value"], d["ticks"], d["stepId"]) == ("", 0, 0)


# ---------------------------------------------------------------------------
# Failure locations and recorded sources
# ---------------------------------------------------------------------------

GO_PANIC = """panic: runtime error: integer divide by zero

goroutine 1 [running]:
main.mean(...)
\t/w/main.go:29
main.summarize({0xc000012345, 0x2, 0x2})
\t/w/main.go:35 +0x85
main.main()
\t/w/main.go:51 +0x6c
exit status 2"""

RUST_WORKER_PANIC = """thread '<unnamed>' panicked at src/main.rs:5:9:
worker failed: empty batch
note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace
thread 'main' panicked at src/main.rs:12:31:
called `Result::unwrap()` on an `Err` value: Any { .. }"""


def test_a_message_in_a_language_without_its_own_pattern_is_read_as_file_and_line():
    # Go prints the innermost frame first, as `<file>:<line>` lines.
    assert failure_locations(GO_PANIC) == [
        ("/w/main.go", 29, ""), ("/w/main.go", 35, ""), ("/w/main.go", 51, "")]
    assert program_failure_location(GO_PANIC, ["/w/main.go"]) == ("/w/main.go", 29, "")


def test_a_panic_caused_by_an_earlier_one_comes_after_it():
    # main unwraps the join of a worker thread that panicked: the worker's
    # panic, printed first, is the failure; main's is its consequence.
    assert failure_locations(RUST_WORKER_PANIC) == [("src/main.rs", 5, ""), ("src/main.rs", 12, "")]
    assert program_failure_location(RUST_WORKER_PANIC, ["/w/src/main.rs"]) == \
        ("/w/src/main.rs", 5, "")


@pytest.mark.parametrize("named,recorded,expected", [
    # Written relative to the current directory.
    ("./src/main.rs", ["/home/u/proj/src/main.rs", "/home/u/proj/src/lib.rs"],
     "/home/u/proj/src/main.rs"),
    # Relative, into a dot-directory (`python .github/scripts/check.py`).
    (".github/scripts/check.py", ["/w/repo/.github/scripts/check.py", "/w/repo/main.py"],
     "/w/repo/.github/scripts/check.py"),
    # A Windows traceback names the file as it was recorded, backslashes and all.
    ("C:\\w\\main.py", ["C:\\w\\main.py", "C:\\w\\stats.py"], "C:\\w\\main.py"),
    # Two recorded files end the same way: the earlier-listed one, as the
    # failing location prefers the earliest-listed source.
    ("src/main.rs", ["/p/app/src/main.rs", "/p/vendor/cli/src/main.rs"], "/p/app/src/main.rs"),
])
def test_match_source_finds_the_recorded_file_a_message_names(named, recorded, expected):
    assert match_source(named, recorded) == expected


# ---------------------------------------------------------------------------
# Identifiers, called names and code values on a source line
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("line,expected", [
    # A call written with a space before its parenthesis is still a call.
    ("  total = compute_total (items, n);", ["total", "items", "n"]),
    # An attribute written with a space after its dot is still an attribute.
    ("    share = order. amount / n", ["share", "order", "n"]),
])
def test_identifiers_see_calls_and_attributes_through_spaces(line, expected):
    assert identifiers(line) == expected


@pytest.mark.parametrize("line,expected", [
    ("        exported.extend(page(items, number, size))", ["extend", "page"]),
    # Each name once; `len` is a keyword, and a call inside a string is text.
    ('    avg = mean(xs) + mean (ys) if len(xs) else fallback("f(x)")', ["mean", "fallback"]),
    ("    return total / n", []),
])
def test_called_names_are_the_functions_a_line_calls_each_once_in_order(line, expected):
    assert called_names(line) == expected


@pytest.mark.parametrize("value,is_code", [
    ("<function mean at 0x7f3a2c1e8f40>", True),
    ("<class 'shop.Order'>", True),
    ("<module 'json' from '/usr/lib/python3.12/json/__init__.py'>", True),
    ("<built-in function len>", True),
    ("<bound method Order.total of <shop.Order object at 0x7f3a2c1e9010>>", True),
    # The backend's Raw spelling of a function value.
    ('Raw { r: "<function mean at 0x7f3a2c1e8f40>" }', True),
    ("<shop.Order object at 0x7f3a2c1e9010>", False),
    ("[1, 2, 3]", False),
    ("'<function>'", False),
    ("", False),
    (None, False),
])
def test_values_that_are_code_are_functions_classes_and_modules(value, is_code):
    assert _is_code_value(value) is is_code


# ---------------------------------------------------------------------------
# Root candidates
# ---------------------------------------------------------------------------


def test_the_deepest_return_statement_a_value_came_out_of_ranks_first():
    # The return descent adds a callee's return statement after its caller's,
    # so the deepest is the last one (the docs' example ranks page's return,
    # hop 10, before export's, hop 8).
    src = "/w/shop/src/main.py"
    hops = [
        Hop(0, "symptom", src, 28, "main", "    assert not missing", "orders missing"),
        Hop(1, "root", src, 27, "main", "    missing = [o for o in orders if o not in exported]",
            "the chain of missing ends at a computational", 0.9, origin_kind="computational",
            variable="missing"),
        Hop(2, "data", src, 19, "export", "    return exported",
            "export returned [1, 2, 3, 4, 6] from here", 0.8, origin_kind="returnCapture"),
        Hop(3, "data", src, 10, "page", "    return items[start:start + size - 1]",
            "page returned [16, 17, 18, 19] from here", 0.8, origin_kind="returnCapture"),
    ]
    assert rank_roots(hops, ["missing"]) == [3, 2, 1]


def test_an_outside_read_ranks_with_the_computations_before_conditions_and_other_roots():
    hops = [
        Hop(0, "symptom", "/w/app.py", 12, "main", "    assert total >= 0, total", "total=-3"),
        Hop(1, "control", "/w/app.py", 11, "main", "    while total > limit:",
            "the condition executed before this point in the same call", 0.6),
        Hop(2, "root", "/w/app.py", 4, "main", "    limit = 10",
            "the chain of limit ends at a literal: 10", 1.0, origin_kind="literal",
            variable="limit"),
        Hop(3, "root", "/w/app.py", 7, "main", "    total = int(sys.stdin.readline())",
            "the chain of total ends at a readFromExternal: sys.stdin.readline()", 0.7,
            origin_kind="readFromExternal", variable="total"),
    ]
    assert rank_roots(hops, ["total"]) == [3, 1, 2]


def test_a_data_hop_that_computes_is_evidence_after_the_roots():
    # A copy (trivialCopy) is no evidence; a computation is, after the roots.
    hops = [
        Hop(0, "symptom", "/w/stats.py", 14, "mean", "    return total / n",
            "ZeroDivisionError: division by zero"),
        Hop(1, "data", "/w/stats.py", 13, "mean", "    n = count - skipped",
            "n ← count - skipped", 0.9, origin_kind="computational", variable="n"),
        Hop(2, "data", "/w/stats.py", 12, "mean", "    count = n_values", "count ← n_values",
            0.95, origin_kind="trivialCopy", variable="count"),
        Hop(3, "root", "/w/stats.py", 8, "mean", "    skipped = 0",
            "the chain of skipped ends at a literal: 0", 1.0, origin_kind="literal",
            variable="skipped"),
    ]
    assert rank_roots(hops, ["n"]) == [3, 1]


# ---------------------------------------------------------------------------
# The text rendering
# ---------------------------------------------------------------------------

MEAN_SYMPTOM = {"kind": "error", "path": "/w/stats/main.py", "line": 29, "function": "mean",
                "ticks": 72, "description": "ZeroDivisionError: division by zero"}
LONG_VALUE = "n=0 total=0 values=[] groups={'north': [3, 1, 4], 'south': []}"
LONG_SOURCE = "    n = len(values) if values is not None else len(default_values_for_this_group)"
LONG_NOTE = ("value origin of groups: the variable `groups` is not in scope at step 70 in "
             "summarize; a frame that defines it, such as main at /w/stats/main.py:47, has to "
             "be selected before its origin can be walked")


def mean_path() -> FailurePath:
    """A ZeroDivisionError in ``mean``, with one hop of each kind: values
    shown bare (symptom, control) and as ``variable=value`` (root), a data hop
    with no value, a source line and a value too long to show whole, and a
    caller with no location. Two more hops were cut by ``max_hops``."""
    src = "/w/stats/main.py"
    hops = [
        Hop(0, "symptom", src, 29, "mean", "        return total / n",
            "ZeroDivisionError: division by zero", 1.0, value=LONG_VALUE, ticks=72),
        Hop(1, "control", src, 27, "mean", "    if values is None:",
            "the nearest enclosing condition in the source", 0.6, value="values=[]"),
        Hop(2, "data", src, 28, "mean", LONG_SOURCE, "n ← len(values)", 0.9,
            origin_kind="functionCall", variable="n", step_id=70),
        Hop(3, "root", src, 35, "summarize", "    out[key] = mean(values)",
            "the chain of values ends at a parameterAtRecordStart: values", 0.5,
            origin_kind="parameterAtRecordStart", variable="values", value="[]"),
        Hop(4, "call", "", 0, "", "", "", 1.0),
    ]
    return FailurePath(symptom=dict(MEAN_SYMPTOM), hops=hops, root_candidates=[1, 3],
                       truncated=2, notes=["the origin chain of values was truncated at 12 hops",
                                           LONG_NOTE])


def test_render_text_lays_out_the_symptom_each_hop_and_what_to_check():
    # Columns: index (2), kind (8), file:line (22) and function (12), a space
    # after each; then the source line (60 characters at most), the origin
    # kind of a data or root hop and its value (40 at most), two spaces apart;
    # then why the hop is there on its own `↳` line.
    fp = mean_path()
    assert render_text(fp, fp.hops, 0) == "\n".join([
        "# Failure path — symptom: ZeroDivisionError: division by zero"
        " at stats/main.py:29 (ticks=72)",
        " 0 symptom  stats/main.py:29       mean          return total / n  "
        + cut(LONG_VALUE, 40),
        "      ↳ ZeroDivisionError: division by zero",
        " 1 control  stats/main.py:27       mean          if values is None:  values=[]",
        "      ↳ the nearest enclosing condition in the source",
        " 2 data     stats/main.py:28       mean          " + cut(LONG_SOURCE.strip(), 60)
        + "  (functionCall)",
        "      ↳ n ← len(values)",
        " 3 root     stats/main.py:35       summarize     out[key] = mean(values)"
        "  (parameterAtRecordStart) values=[]",
        "      ↳ the chain of values ends at a parameterAtRecordStart: values",
        " 4 call     ?" + " " * 22 + "-" + " " * 11,
        "root candidates: 1, 3",
        "truncated: 2 more hop(s) — raise max_hops or budget_tokens",
        "note: the origin chain of values was truncated at 12 hops",
        "note: " + cut(LONG_NOTE, 160),
    ])


def test_only_the_root_candidates_shown_are_listed_and_dropped_hops_are_counted():
    fp = mean_path()
    out = render_text(fp, [h for h in fp.hops if h.index != 3], 1)
    # Hop 3 was dropped to fit: it is no longer a candidate to check, and it
    # counts with the two hops max_hops cut.
    assert ("\nroot candidates: 1\n"
            "truncated: 3 more hop(s) — raise max_hops or budget_tokens\n") in out


@pytest.mark.parametrize("kind", ["symptom", "control", "data", "root", "call"])
def test_the_origin_kind_is_shown_on_data_and_root_hops_only(kind):
    hop = Hop(1, kind, "/w/stats/main.py", 28, "mean", "n = len(values)",
              origin_kind="functionCall")
    fp = FailurePath(symptom=dict(MEAN_SYMPTOM), hops=[hop], root_candidates=[])
    line = render_text(fp, [hop], 0).splitlines()[1]
    assert line.endswith("n = len(values)  (functionCall)") is (kind in ("data", "root"))
    assert line.endswith("n = len(values)") is (kind not in ("data", "root"))


def test_a_symptom_without_a_location_or_a_moment_says_so():
    fp = FailurePath(symptom={"kind": "output", "description": "output 'total: -3'"},
                     hops=[Hop(0, "symptom", because="output 'total: -3'")], root_candidates=[])
    assert render_text(fp, fp.hops, 0) == "\n".join([
        "# Failure path — symptom: output 'total: -3' at unknown location",
        " 0 symptom  ?" + " " * 22 + "-" + " " * 11,
        "      ↳ output 'total: -3'",
        "root candidates: none found",
    ])


# ---------------------------------------------------------------------------
# The JSON rendering
# ---------------------------------------------------------------------------


def stats_path(truncated: int = 0) -> FailurePath:
    src = "/w/stats.py"
    return FailurePath(
        symptom={"kind": "value", "path": src, "line": 14, "function": "mean", "ticks": 40,
                 "description": "n=0"},
        hops=[Hop(0, "symptom", src, 14, "mean", "return total / n", "n=0", 1.0, value="n=0",
                  ticks=40),
              Hop(1, "data", src, 12, "mean", "n = len(values)", "n ← len(values)", 0.9,
                  origin_kind="functionCall", variable="n", step_id=38)],
        root_candidates=[1], truncated=truncated,
        notes=["the origin chain of n was truncated at 12 hops"])


def test_render_json_is_compact_utf8_with_the_documented_fields():
    # `symptom`, `hops`, `rootCandidates`, `truncated`, `notes`, without
    # spaces and without escaping `←`: the budget counts characters.
    assert render_json(stats_path()) == (
        '{"symptom":{"kind":"value","path":"/w/stats.py","line":14,"function":"mean",'
        '"ticks":40,"description":"n=0"},'
        '"hops":[{"index":0,"kind":"symptom","path":"/w/stats.py","line":14,'
        '"function":"mean","sourceText":"return total / n","because":"n=0",'
        '"confidence":1.0,"value":"n=0","ticks":40},'
        '{"index":1,"kind":"data","path":"/w/stats.py","line":12,"function":"mean",'
        '"sourceText":"n = len(values)","because":"n ← len(values)","confidence":0.9,'
        '"originKind":"functionCall","variable":"n","stepId":38}],'
        '"rootCandidates":[1],"truncated":0,'
        '"notes":["the origin chain of n was truncated at 12 hops"]}')


def test_render_json_lists_only_the_root_candidates_shown_and_counts_dropped_hops():
    fp = stats_path(truncated=2)
    doc = json.loads(render_json(fp))
    assert (doc["rootCandidates"], doc["truncated"]) == ([1], 2)
    doc = json.loads(render_json(fp, [fp.hops[0]], 1))
    assert (doc["rootCandidates"], doc["truncated"]) == ([], 3)


# ---------------------------------------------------------------------------
# Fitting the budget
# ---------------------------------------------------------------------------


def export_path(budget: int = 1500) -> FailurePath:
    """A path shaped like the docs' example: ``page()`` returns one item too
    few, so the export misses orders and ``main``'s assertion fails."""
    src = "/w/shop/src/main.py"
    hops = [
        Hop(0, "symptom", src, 28, "main", '    assert not missing, f"missing: {missing}"',
            "uncaught exception in main: orders missing from the export: [5, 10, 15, 20]",
            1.0, value="missing=[5, 10, 15, 20] exported=[1, 2, 3, 4, 6, 7, 8, 9, 11, 12]",
            ticks=912),
        Hop(1, "control", src, 17, "export", "    for number in range(pages(items, size)):",
            "the condition executed before this point in the same call", 0.6,
            value="number=3 size=5"),
        Hop(2, "data", src, 10, "page", "    return items[start:start + size - 1]",
            "page returned [16, 17, 18, 19] from here", 0.8, origin_kind="returnCapture",
            value="start=15 size=5", ticks=870),
        Hop(3, "data", src, 18, "export", "        exported.extend(page(items, number, size))",
            "exported ← exported.extend(page(items, number, size))", 0.9,
            origin_kind="functionCall", variable="exported", step_id=871),
        Hop(4, "root", src, 16, "export", "    exported = []",
            "the chain of exported ends at a literal: []", 1.0, origin_kind="literal",
            variable="exported"),
        Hop(5, "root", src, 27, "main", "    missing = [o for o in orders if o not in exported]",
            "the chain of missing ends at a computational: "
            "[o for o in orders if o not in exported]", 0.9, origin_kind="computational",
            variable="missing"),
        Hop(6, "call", src, 31, "<module>", "main()", "<module> called main", 1.0),
        Hop(7, "call", "/w/shop/run.py", 3, "<toplevel>", "import src.main",
            "<toplevel> called <module>", 1.0),
    ]
    symptom = {"kind": "error", "path": src, "line": 28, "function": "main", "ticks": 912,
               "description": hops[0].because}
    # As rank_roots ranks them for the symptom's variables: the return
    # statement, the computation, then the literal.
    return FailurePath(symptom=symptom, hops=hops, root_candidates=[2, 5, 4], budget=budget)


#: The order hops leave export_path() as the budget shrinks: the calls, the
#: far end first; the control hop; the data hop that is not a top-two root
#: candidate; the root that is only the third candidate; then the top two
#: candidates, the lower-ranked first. The symptom never leaves.
EXPORT_DROP_ORDER = [7, 6, 1, 3, 4, 5, 2]


def renderings_while_dropping(fp: FailurePath, order: list[int], fmt: str) -> list[str]:
    """The rendering of ``fp`` after each hop in ``order`` is dropped, from
    the whole path to the symptom alone; in text, last, the symptom alone with
    its values cut to 12 characters."""
    def rendering(kept: list[Hop], value_limit: int = 40) -> str:
        dropped = len(fp.hops) - len(kept)
        if fmt == "text":
            return render_text(fp, kept, dropped, value_limit)
        return render_json(fp, kept, dropped)

    kept = list(fp.hops)
    steps = [rendering(kept)]
    for index in order:
        kept = [h for h in kept if h.index != index]
        steps.append(rendering(kept))
    if fmt == "text":
        steps.append(rendering(kept, 12))
    return steps


@pytest.mark.parametrize("fmt", ["text", "json"])
def test_fit_to_budget_drops_calls_then_control_then_data_then_roots_never_the_symptom(fmt):
    fp = export_path()
    steps = renderings_while_dropping(fp, EXPORT_DROP_ORDER, fmt)
    sizes = [estimate_tokens(s) for s in steps]
    # Each step is smaller than the one before, so a budget of exactly one
    # step's size is met there and not before.
    assert all(a > b for a, b in zip(sizes, sizes[1:]))
    for expected in steps:
        assert fit_to_budget(fp, estimate_tokens(expected), fmt) == expected


@pytest.mark.parametrize("fmt", ["text", "json"])
def test_fit_to_budget_never_exceeds_the_budget_and_keeps_the_symptom(fmt):
    fp = export_path()
    steps = renderings_while_dropping(fp, EXPORT_DROP_ORDER, fmt)
    for budget in range(estimate_tokens(steps[-1]), estimate_tokens(steps[0]) + 1):
        out = fit_to_budget(fp, budget, fmt)
        assert estimate_tokens(out) <= budget
        if fmt == "text":
            assert out.splitlines()[1].startswith(" 0 symptom  src/main.py:28 ")
        else:
            assert json.loads(out)["hops"][0]["kind"] == "symptom"


@pytest.mark.parametrize("fmt", ["text", "json"])
def test_a_budget_too_small_for_the_symptom_alone_is_refused(fmt):
    fp = export_path()
    smallest = estimate_tokens(renderings_while_dropping(fp, EXPORT_DROP_ORDER, fmt)[-1])
    with pytest.raises(ValueError, match="too small for this failure path's symptom line"):
        fit_to_budget(fp, smallest - 1, fmt)


def test_to_json_is_the_json_twin_within_the_path_s_own_budget():
    fp = export_path(budget=200)
    out = fp.to_json()
    doc = json.loads(out)
    assert list(doc) == ["symptom", "hops", "rootCandidates", "truncated", "notes"]
    assert estimate_tokens(out) <= 200
    assert doc["hops"][0]["kind"] == "symptom"
    assert 0 < doc["truncated"] == len(fp.hops) - len(doc["hops"])
