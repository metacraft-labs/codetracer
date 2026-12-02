"""Unit tests for Failure Path's pure parts: reading failure locations out of
each language's error text, picking identifiers off a source line,
recognising conditions, ranking root candidates and fitting the budget.

They take strings and hop lists as plain data. The walk over a real trace
(symptom resolution, value origin, control and call hops) is tested end to
end through the MCP server in ``src/backend-manager/tests/mcp_digest_test.rs``.
The error texts below are copied from the interpreters' and runtimes' real
output for the digest fixtures.
"""

from __future__ import annotations

import json

import pytest

from codetracer.digest import estimate_tokens
from codetracer.failure_path import (
    FailurePath,
    Hop,
    failure_locations,
    fit_to_budget,
    identifiers,
    is_condition,
    match_source,
    rank_roots,
)

PYTHON_TRACEBACK = '''Traceback (most recent call last):
  File "/w/main.py", line 51, in <module>
    main()
  File "/w/main.py", line 35, in summarize
    out[key] = mean(values)
  File "/w/main.py", line 29, in mean
    return total / n
ZeroDivisionError: division by zero'''

RUBY_ERROR = '''main.rb:33:in `main': webhook was not delivered (RuntimeError)
\tfrom main.rb:36:in `<main>\''''

RUST_PANIC = '''thread 'main' (2219860) panicked at /w/src/main.rs:27:5:
assertion `left == right` failed'''

NIM_TRACE = '''/w/main.nim(29) main
/w/main.nim(27) main
/nix/store/x-nim/lib/std/assertions.nim(45) failedAssertImpl
/nix/store/x-nim/lib/system/fatal.nim(62) sysFatal
Error: unhandled exception: main.nim(27, 3) `diff == 0` [AssertionDefect]'''

C_ASSERT = "main: /w/main.c:25: mean: Assertion `n > 0' failed."


def test_failure_locations_are_innermost_first_per_language():
    assert failure_locations(PYTHON_TRACEBACK)[0] == ("/w/main.py", 29, "mean")
    assert failure_locations(RUBY_ERROR)[0] == ("main.rb", 33, "main")
    assert failure_locations(RUST_PANIC)[0][:2] == ("/w/src/main.rs", 27)
    # Nim prints the outermost frame first and the runtime's own frames last;
    # the recorded-source filter (match_source) skips those.
    nim = failure_locations(NIM_TRACE)
    sources = ["/w/main.nim"]
    first_recorded = next(loc for loc in nim if match_source(loc[0], sources))
    assert first_recorded[:2] == ("/w/main.nim", 27)
    assert failure_locations(C_ASSERT)[0] == ("/w/main.c", 25, "mean")
    assert failure_locations("nothing here") == []


def test_match_source_by_exact_path_and_suffix():
    files = ["/home/u/proj/src/main.rs", "/home/u/proj/src/lib.rs"]
    assert match_source("/home/u/proj/src/main.rs", files) == files[0]
    assert match_source("src/main.rs", files) == files[0]
    assert match_source("main.rs", files) == files[0]
    assert match_source("other.rs", files) is None


@pytest.mark.parametrize("line,expected", [
    ("    return total / n", ["total", "n"]),
    ("    n = len(values)  # count", ["n", "values"]),
    ('  raise "gave up after #{attempts}" unless ok', ["ok", "attempts"]),
    ('        raise StockError(f"pick {e.id} of {e.qty} with only {stock[e.sku]}")', ["e", "stock"]),
    ("x = foo(a.b, c)", ["x", "a", "c"]),
    ("  doAssert n > 0, \"mean of an empty group\"", ["n"]),
])
def test_identifiers_skip_keywords_strings_calls_and_attributes(line, expected):
    assert identifiers(line) == expected


@pytest.mark.parametrize("line,expected", [
    ("    if k in groups:", True),
    ("  } else if (w->count > WINDOW) {", True),
    ("  if (w->count > WINDOW) {", True),
    ("    while number * size < len(items):", True),
    ("  for i in 0 ..< items.len - 1:", True),
    ("  raise 'x' unless ok", False),
    ("  assert(n > 0);", True),
    ("    total += v", False),
    ("  let n = values.len", False),
    ("  doAssert diff == 0", True),
])
def test_conditions(line, expected):
    assert is_condition(line) is expected


def hops_fixture() -> list[Hop]:
    return [
        Hop(0, "symptom", "/w/main.py", 29, "mean", "return total / n", "ZeroDivisionError"),
        Hop(1, "data", "/w/main.py", 28, "mean", "n = len(values)", "n ← len(values)",
            0.9, origin_kind="functionCall", variable="n"),
        Hop(2, "root", "/w/main.py", 28, "mean", "n = len(values)", "computation", 0.9,
            origin_kind="computational", variable="n"),
        Hop(3, "control", "/w/main.py", 34, "summarize", "for key, values in groups.items():",
            "nearest condition", 0.6),
        Hop(4, "root", "/w/main.py", 35, "summarize", "out[key] = mean(values)", "unknown", 0.3,
            origin_kind="unknownSource", variable="values"),
        Hop(5, "call", "/w/main.py", 35, "summarize", "out[key] = mean(values)", "summarize called mean"),
        Hop(6, "call", "/w/main.py", 47, "main", "groups = split_by_key(rows, keys)", "main called summarize"),
    ]


def test_root_ranking_puts_computations_first_then_conditions_on_symptom_variables():
    hops = hops_fixture()
    assert rank_roots(hops, ["values", "n"]) == [2, 3, 4]
    assert rank_roots(hops, ["total"]) == [2, 4]


@pytest.mark.parametrize("budget", [200, 300, 500, 1500])
@pytest.mark.parametrize("fmt", ["text", "json"])
def test_fit_to_budget_never_exceeds_and_drops_calls_first(budget, fmt):
    hops = hops_fixture()
    fp = FailurePath(symptom={"kind": "error", "path": "/w/main.py", "line": 29, "ticks": 72,
                              "description": "uncaught exception in mean: division by zero"},
                     hops=hops, root_candidates=rank_roots(hops, ["n"]), budget=budget)
    out = fit_to_budget(fp, budget, fmt)
    assert estimate_tokens(out) <= budget
    if fmt == "json":
        doc = json.loads(out)
        kinds = [h["kind"] for h in doc["hops"]]
        assert kinds[0] == "symptom"
        # Calls go before data, and the top root candidate stays.
        if "call" in kinds:
            assert "data" in kinds
        assert any(h["index"] == 2 for h in doc["hops"])
        assert doc["truncated"] == len(hops) - len(doc["hops"])
    else:
        assert out.startswith("# Failure path — symptom: uncaught exception in mean")
        assert "root candidates:" in out


def test_fit_to_budget_reports_what_it_dropped():
    hops = hops_fixture()
    fp = FailurePath(symptom={"kind": "error", "path": "/w/main.py", "line": 29,
                              "description": "x" * 50}, hops=hops,
                     root_candidates=[2], budget=200)
    out = fit_to_budget(fp, 200, "text")
    if len(out.splitlines()) < len(hops) + 2:
        assert "truncated:" in out
