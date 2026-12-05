"""How :class:`codetracer.trace.Trace` reads the daemon's wire shapes."""

from __future__ import annotations

from codetracer.trace import Trace


def test_a_call_search_hit_is_named_from_its_raw_name():
    # A call search answers the backend's raw `Call` objects, which carry
    # the function name in `rawName` and no `name` (a native recording's
    # search hit, as ct/py-search-calltrace forwards it).
    hit = {
        "key": "native-search:7:5",
        "rawName": "mean",
        "depth": 5,
        "location": {"path": "/work/main.c", "line": 26, "rrTicks": 60867},
    }
    call = Trace._parse_call(hit)
    assert call.function_name == "mean"
    assert (call.location.path, call.location.line, call.depth) == ("/work/main.c", 26, 5)


def test_a_call_trace_row_keeps_its_name():
    row = {"name": "parse_row", "rawName": "main::parse_row", "depth": 2, "location": {}}
    assert Trace._parse_call(row).function_name == "parse_row"
