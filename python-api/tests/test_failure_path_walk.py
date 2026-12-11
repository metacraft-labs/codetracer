"""Failure Path's walk over a recording: symptom resolution, value origin,
control and call hops, the descent into callees' return statements, ranking
and truncation (``codetracer.failure_path.failure_path``).

Why a fake trace: the walk is tested end to end through the MCP server in
``src/backend-manager/tests/mcp_digest_test.rs``, which needs real recordings
and cannot run everywhere. ``Recording`` below stands in for ``Trace`` with
just the public surface the walk calls (positions, navigation, breakpoints,
stack, locals, sources, events, call trace, value trace, value origin) and
answers with the package's own types, shaped like a small recording. The
facts about real recordings it models come from ``.agents/codebase-insights.txt``
("Agent digest tools"):

* a Python recording keeps no traceback or error event for an uncaught
  exception, only ``Raw`` return values carrying its message on every call it
  unwound;
* on a DB trace ``ticks`` is the step index, and ``goto_ticks`` refuses a step
  without source;
* ``step_over`` onto the last step moves there and raises ``StopIteration``;
* value origin does not descend into a callee's return (``x = f(...)`` ends
  "computational"): Failure Path does that itself.

Every assertion is on the resulting ``FailurePath`` (its symptom, hops, root
candidates, notes, truncation and rendering), never on which trace methods
the walk called. The contract is ``get_failure_path`` in
``docs/book/src/reference/mcp-tools.md`` and the wire shape of origin chains in
``docs/book/src/reference/origin-kinds.md``.
"""

from __future__ import annotations

import itertools
import json
from collections import namedtuple

import pytest

from codetracer.exceptions import NavigationError, TraceError
from codetracer.failure_path import failure_path
from codetracer.origin import OriginChain
from codetracer.types import Call, Event, FlowStep, Frame, Location, ValueTrace, Variable

#: A source step: its moment, place, stack (innermost first, ``None`` where the
#: backend has no frames) and locals (``None`` where it has none).
Step = namedtuple("Step", "ticks path line frames locals")


class Recording:
    """A small recording answering the public ``Trace`` surface the walk uses.

    Navigation moves between ``steps`` and raises ``StopIteration`` at either
    end, as ``Trace`` does; ``continue_*`` stop at the breakpoints set.
    ``flows`` are value traces, one list of ``FlowStep`` per call;
    ``chains`` are value-origin wire bodies keyed by (variable, ticks of the
    step asked at). ``refused`` are ticks ``goto_ticks`` refuses."""

    def __init__(self, sources, steps, calls=(), events=(), flows=(), chains=None,
                 refused=()):
        self._sources = dict(sources)
        self.source_files = list(self._sources)
        self.language = "python"
        self._steps, self._calls, self._events = list(steps), calls, events
        self._flows, self._chains = list(flows), dict(chains or {})
        self._refused = set(refused)
        self._at = 0
        self._bps: dict = {}
        self._ids = itertools.count(1)
        self.total_events = len(events or ())

    @property
    def ticks(self):
        return self._steps[self._at].ticks

    @property
    def location(self):
        s = self._steps[self._at]
        return Location(s.path, s.line)

    def goto_ticks(self, ticks):
        for i, s in enumerate(self._steps):
            if s.ticks == ticks and ticks not in self._refused:
                self._at = i
                return self.location
        raise NavigationError(f"no source step at ticks {ticks}")

    def _run(self, order, end):
        for i in order:
            if (self._steps[i].path, self._steps[i].line) in self._bps.values():
                self._at = i
                return self.location
        self._at = end
        raise StopIteration("reached the end of the trace")

    def continue_forward(self):
        return self._run(range(self._at + 1, len(self._steps)), len(self._steps) - 1)

    def continue_reverse(self):
        return self._run(range(self._at - 1, -1, -1), 0)

    def step_over(self):
        depth = len(self._steps[self._at].frames or ())
        self._at = next((i for i in range(self._at + 1, len(self._steps))
                         if len(self._steps[i].frames or ()) <= depth), len(self._steps) - 1)
        if self._at == len(self._steps) - 1:
            raise StopIteration("reached the end of the trace")
        return self.location

    def stack_trace(self):
        frames = self._steps[self._at].frames
        if frames is None:
            raise TraceError("no frames at this step")
        return [Frame(fn, Location(p, ln)) for fn, p, ln in frames]

    def locals(self, depth=3, count_budget=3000):
        values = self._steps[self._at].locals
        if values is None:
            raise TraceError("no locals at this step")
        return [Variable(k, v) for k, v in values.items()][:count_budget]

    def read_source(self, path):
        if path not in self._sources:
            raise TraceError(f"the recording has no copy of {path}")
        return self._sources[path]

    def events(self, start=0, count=100, type_filter=None, search=None):
        if self._events is None:
            raise TraceError("events unavailable")
        return list(self._events)[start:start + count]

    def calltrace(self, start=0, count=50, depth=10):
        if self._calls is None:
            raise TraceError("call trace unavailable")
        return [c for c in self._calls if c.depth <= depth][start:start + count]

    def value_trace(self, path, line, mode="call"):
        for flow in self._flows:
            if any((s.location.path, s.location.line) == (path, line) for s in flow):
                return ValueTrace(steps=list(flow))
        raise TraceError(f"no value trace at {path}:{line}")

    def value_origin(self, expression, *, step=None, frame=None, max_hops=16, **_):
        wire = self._chains.get((expression, self.ticks if step is None else step))
        if wire is None:
            raise TraceError(f"cannot resolve {expression!r} here")
        if len(wire["hops"]) > max_hops:  # the backend's per-request cap
            wire = dict(wire, hops=wire["hops"][:max_hops], truncated=True,
                        terminator={"kind": "depthLimit", "expression": ""})
        return OriginChain.from_wire(wire)

    def add_breakpoint(self, path, line):
        if path not in self.source_files:
            raise TraceError(f"cannot bind a breakpoint in {path}")
        bp = next(self._ids)
        self._bps[bp] = (path, line)
        return bp

    def remove_breakpoint(self, bp):
        if self._bps.pop(bp, None) is None:
            raise TraceError(f"no breakpoint {bp}")


def hop(kind, target, source, path, line, text, step, conf=0.9, operands=(), var=None,
        into=None):
    """One origin hop in the daemon's wire shape (camelCase)."""
    d = {"kind": kind, "targetExpr": target, "sourceExpr": source, "sourceVariable": var,
         "location": {"path": path, "line": line}, "sourceText": text, "stepId": step,
         "operandSnapshots": [{"name": n, "value": v, "sourceStep": s} for n, v, s in operands]}
    if conf is not None:
        d["confidence"] = conf
    if into:
        d["frameTransition"] = {"kind": "parameterPass", "fromFunction": into[0],
                                "toFunction": into[1], "callKey": 1}
    return d


def chain(hops, kind, expr, function=None, source_line=None, conf=0.9):
    return {"hops": list(hops), "confidence": conf,
            "terminator": {"kind": kind, "expression": expr, "function": function,
                           "sourceLine": source_line}}


def call(name, path, line, depth, ticks, returned=None, raw=False):
    rv = None if returned is None else Variable("return", returned, "Raw" if raw else None)
    return Call(name, Location(path, line), return_value=rv, depth=depth, ticks=ticks)


def flow(path, rows):
    """A call's value trace: (ticks, line, values before, values after) rows."""
    return [FlowStep(Location(path, ln), ticks=t, before_values=b, after_values=a)
            for t, ln, b, a in rows]


def summary(fp):
    """The hops as (index, kind, line, function, value) for compact comparison."""
    return [(h.index, h.kind, h.line, h.function, h.value) for h in fp.hops]


# ---------------------------------------------------------------------------
# The documentation's example: an export that drops one order per page. The
# assertion in main fails on `missing`, whose value came out of `page`'s return
# statement two calls down. A Python recording: no error event, the message is
# on the Raw return values of the calls it unwound.
# ---------------------------------------------------------------------------

EXPORT = "/w/src/main.py"
EXPORT_SOURCE = '''"""Export orders page by page."""


def load_orders():
    return list(range(1, 11))


def page(items, number, size):
    start = number * size
    return items[start:start + size - 1]


def export(items, size):
    exported = []
    number = 0
    while number * size < len(items):
        exported.extend(page(items, number, size))
        number += 1
    return exported


def main():
    orders = load_orders()
    exported = export(orders, 5)
    missing = [o for o in orders if o not in exported]
    print(f"exported {len(exported)} orders")
    assert not missing, f"orders missing from the export: {missing}"


main()
'''
ORDERS = "[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]"
EXPORTED = "[1, 2, 3, 4, 6, 7, 8, 9]"
MISSING_MESSAGE = "orders missing from the export: [5, 10]"


def export_recording(**changes):
    p, top = EXPORT, [("<__main__>", EXPORT, 1), ("<toplevel>", EXPORT, 1)]
    in_export = [("export", p, 17), ("main", p, 24)]
    o, e, sz = ORDERS, EXPORTED, "5"
    rows = [  # ticks, function, line, callers, locals
        (1, "main", 23, [], {}),
        (2, "load_orders", 5, [("main", p, 23)], {}),
        (3, "main", 24, [], {"orders": o}),
        (4, "export", 14, [("main", p, 24)], {"items": o, "size": sz}),
        (5, "export", 15, [("main", p, 24)], {"items": o, "size": sz, "exported": "[]"}),
        (6, "export", 16, [("main", p, 24)], {"items": o, "size": sz, "exported": "[]",
                                               "number": "0"}),
        (7, "export", 17, [("main", p, 24)], {"items": o, "size": sz, "exported": "[]",
                                               "number": "0"}),
        (8, "page", 9, in_export, {"items": o, "number": "0", "size": sz}),
        (9, "page", 10, in_export, {"items": o, "number": "0", "size": sz, "start": "0"}),
        (10, "export", 18, [("main", p, 24)], {"items": o, "size": sz,
                                                "exported": "[1, 2, 3, 4]", "number": "0"}),
        (11, "export", 16, [("main", p, 24)], {"items": o, "size": sz,
                                                "exported": "[1, 2, 3, 4]", "number": "1"}),
        (12, "export", 17, [("main", p, 24)], {"items": o, "size": sz,
                                                "exported": "[1, 2, 3, 4]", "number": "1"}),
        (13, "page", 9, in_export, {"items": o, "number": "1", "size": sz}),
        (14, "page", 10, in_export, {"items": o, "number": "1", "size": sz, "start": "5"}),
        (15, "export", 18, [("main", p, 24)], {"items": o, "size": sz, "exported": e,
                                                "number": "1"}),
        (16, "export", 16, [("main", p, 24)], {"items": o, "size": sz, "exported": e,
                                                "number": "2"}),
        (17, "export", 19, [("main", p, 24)], {"items": o, "size": sz, "exported": e,
                                                "number": "2"}),
        (18, "main", 25, [], {"orders": o, "exported": e}),
        (19, "main", 26, [], {"orders": o, "exported": e, "missing": "[5, 10]"}),
        (20, "main", 27, [], {"orders": o, "exported": e, "missing": "[5, 10]"}),
    ]
    steps = [Step(t, p, ln, [(fn, p, ln)] + callers + top, loc)
             for t, fn, ln, callers, loc in rows]
    calls = [call("<toplevel>", p, 1, 0, 1, MISSING_MESSAGE, raw=True),
             call("<__main__>", p, 1, 1, 1, MISSING_MESSAGE, raw=True),
             call("main", p, 22, 2, 1, MISSING_MESSAGE, raw=True),
             call("load_orders", p, 4, 3, 2, o),
             call("export", p, 13, 3, 4, e),
             call("page", p, 8, 4, 8, "[1, 2, 3, 4]"),
             call("page", p, 8, 4, 13, "[6, 7, 8, 9]")]
    events = [Event("stdout", "exported 8 orders\n", Location(p, 26), ticks=19,
                    content="exported 8 orders\n")]
    loop = {"items": o, "size": sz}
    flows = [
        flow(p, [(1, 23, {}, {}), (3, 24, {}, {}), (18, 25, {}, {}), (19, 26, {}, {}),
                 (20, 27, {}, {})]),
        # The first check of the loop has values only after it ran.
        flow(p, [(4, 14, {}, {}), (5, 15, {}, {}),
                 (6, 16, {}, dict(loop, number="0")), (7, 17, {}, {}), (10, 18, {}, {}),
                 (11, 16, dict(loop, number="1"), dict(loop, number="1")),
                 (12, 17, {}, {}), (15, 18, {}, {}),
                 (16, 16, dict(loop, number="2"), dict(loop, number="2")),
                 (17, 19, {}, {})]),
    ]
    missing_src = "[o for o in orders if o not in exported]"
    orders_chain = chain([hop("functionCall", "orders", "load_orders()", p, 23,
                               "    orders = load_orders()", 3, conf=0.85)],
                         "computational", "load_orders()", "main", conf=0.85)
    exported_chain = chain([hop("functionCall", "exported", "export(orders, 5)", p, 24,
                                "    exported = export(orders, 5)", 18,
                                operands=[("orders", o, 3)])],
                           "computational", "export(orders, 5)", "main")
    extend = "exported.extend(page(items, number, size))"
    chains = {
        ("missing", 20): chain(
            [hop("computational", "missing", missing_src, p, 25,
                 "    missing = " + missing_src, 19,
                 operands=[("orders", o, 3), ("exported", e, 18)])],
            "computational", missing_src, "main", "    missing = " + missing_src),
        ("orders", 3): orders_chain, ("orders", 19): orders_chain,
        ("exported", 18): exported_chain, ("exported", 19): exported_chain,
        # The second time export reaches the extend: the first page's items.
        ("exported", 12): chain(
            [hop("functionCall", "exported", extend, p, 17, "        " + extend, 10, conf=0.8),
             hop("literal", "exported", "[]", p, 14, "    exported = []", 5, conf=None)],
            "literal", "[]", "export"),
        # Inside export, at its return statement: the list was built by
        # extend, one page per loop iteration, from an empty literal.
        ("exported", 17): chain(
            [hop("functionCall", "exported", extend, p, 17, "        " + extend, 15, conf=0.8),
             hop("functionCall", "exported", extend, p, 17, "        " + extend, 10, conf=0.8),
             hop("literal", "exported", "[]", p, 14, "    exported = []", 5, conf=None)],
            "literal", "[]", "export"),
    }
    args = dict(sources={p: EXPORT_SOURCE}, steps=steps, calls=calls, events=events,
                flows=flows, chains=chains)
    args.update(changes)
    return Recording(**args)


def test_an_uncaught_exception_is_traced_into_the_return_statement_its_value_came_from():
    fp = failure_path(export_recording(), max_hops=20)
    # A Python recording keeps no error event: the symptom is where the
    # exception was raised, the last line `main` ran.
    assert fp.symptom == {"kind": "error", "path": EXPORT, "line": 27, "function": "main",
                          "ticks": 20,
                          "description": f"uncaught exception in main: {MISSING_MESSAGE}"}
    assert summary(fp) == [
        (0, "symptom", 27, "main", "missing=[5, 10]"),
        (1, "data", 25, "", None),
        (2, "root", 25, "main", None),
        (3, "data", 23, "", None),
        (4, "root", 23, "main", None),
        (5, "data", 24, "", None),
        (6, "root", 24, "main", None),
        # Failure Path descends into the callees' return statements itself.
        (7, "data", 5, "load_orders", None),
        (8, "data", 19, "export", "items=[1, 2, 3, 4, 5, 6, 7, 8… size=5 "
                                  "exported=[1, 2, 3, 4, 6, 7, 8, 9] number=2"),
        (9, "data", 17, "export", None),
        (10, "data", 14, "export", None),
        (11, "data", 10, "page", "items=[1, 2, 3, 4, 5, 6, 7, 8… number=1 size=5 start=5"),
        (12, "call", 1, "<__main__>", None),
        (13, "call", 1, "<toplevel>", None),
    ]
    h = fp.hops
    assert h[0].source_text == EXPORT_SOURCE.splitlines()[26]
    assert h[0].source_text.startswith("    assert not missing, f")
    assert (h[0].because, h[0].ticks) == (f"uncaught exception in main: {MISSING_MESSAGE}", 20)
    assert [x.path for x in h] == [EXPORT] * 14
    assert (h[1].origin_kind, h[1].variable, h[1].step_id) == ("computational", "missing", 19)
    assert h[1].because == ("missing ← [o for o in orders if o not in exported] "
                            "(operands: orders=[1, 2, 3, 4, 5, 6, 7, 8… "
                            "exported=[1, 2, 3, 4, 6, 7, 8, 9])")
    assert h[2].because == ("the chain of missing ends at a computational: "
                            "[o for o in orders if o not in exported]")
    assert (h[2].origin_kind, h[2].variable) == ("computational", "missing")
    assert h[2].source_text == "    missing = [o for o in orders if o not in exported]"
    assert (h[3].variable, h[3].because) == ("orders", "orders ← load_orders()")
    assert h[4].because == "the chain of orders ends at a computational: load_orders()"
    assert h[6].because == "the chain of exported ends at a computational: export(orders, 5)"
    assert (h[7].source_text, h[7].because, h[7].ticks, h[7].origin_kind) == (
        "return list(range(1, 11))",
        "load_orders returned [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] from here", 2, "returnCapture")
    assert (h[8].source_text, h[8].because, h[8].ticks) == (
        "return exported", f"export returned {EXPORTED} from here", 17)
    assert (h[9].source_text, h[9].variable, h[9].step_id, h[9].origin_kind) == (
        "        exported.extend(page(items, number, size))", "exported", 15, "functionCall")
    assert h[9].because == "exported ← exported.extend(page(items, number, size))"
    assert (h[10].variable, h[10].origin_kind, h[10].confidence) == ("exported", "literal", 0.0)
    assert (h[11].source_text, h[11].because, h[11].ticks) == (
        "return items[start:start + size - 1]", "page returned [6, 7, 8, 9] from here", 14)
    assert [(x.source_text, x.because) for x in h[12:]] == [
        ('"""Export orders page by page."""', "<__main__> called main"),
        ('"""Export orders page by page."""', "<toplevel> called <__main__>")]
    # The data hops carry their origin hops' confidence, the roots their chain's.
    assert [x.confidence for x in h[1:7]] == [0.9, 0.9, 0.85, 0.85, 0.9, 0.9]
    assert (h[7].confidence, h[9].confidence) == (0.8, 0.8)
    # The deepest return statement the wrong value came out of first.
    assert fp.root_candidates == [11, 8, 7, 2, 4, 6, 1]
    assert (fp.truncated, fp.notes) == (0, [])
    doc = json.loads(fp.to_json())
    assert doc["rootCandidates"] == [11, 8, 7, 2, 4, 6, 1] and doc["truncated"] == 0
    assert all(0.0 <= x["confidence"] <= 1.0 for x in doc["hops"])
    lines = fp.text.splitlines()
    assert lines[0] == ("# Failure path — symptom: uncaught exception in main: "
                        f"{MISSING_MESSAGE} at src/main.py:27 (ticks=20)")
    assert lines[-1] == "root candidates: 11, 8, 7, 2, 4, 6, 1"


def test_the_default_hop_budget_keeps_the_symptom_and_the_root_candidates_first():
    fp = failure_path(export_recording())
    # Fourteen hops for twelve places: the symptom, then the root candidates by
    # rank, then the rest in order; what is kept is renumbered.
    assert fp.truncated == 2
    assert [(h.index, h.kind, h.line) for h in fp.hops] == [
        (0, "symptom", 27), (1, "data", 25), (2, "root", 25), (3, "data", 23), (4, "root", 23),
        (5, "data", 24), (6, "root", 24), (7, "data", 5), (8, "data", 19), (9, "data", 17),
        (10, "data", 14), (11, "data", 10)]
    assert fp.root_candidates == [11, 8, 7, 2, 4, 6, 1]
    assert "truncated: 2 more hop(s) — raise max_hops or budget_tokens" in fp.text


def test_a_tight_hop_budget_keeps_the_symptom_and_the_best_root_candidates():
    fp = failure_path(export_recording(), max_hops=3)
    # The walk stops chasing at max_hops + 4 hops (so no descent), adds the
    # calls, then keeps the symptom and the two best root candidates.
    assert [(h.index, h.kind, h.line, h.function) for h in fp.hops] == [
        (0, "symptom", 27, "main"), (1, "root", 25, "main"), (2, "root", 23, "main")]
    assert fp.root_candidates == [1, 2]
    assert fp.truncated == 6


@pytest.mark.parametrize("bad", [0, 41, -1, True, 12.0, "12"])
def test_max_hops_outside_1_to_40_is_refused(bad):
    with pytest.raises(ValueError, match="max_hops must be an integer between 1 and 40"):
        failure_path(export_recording(), max_hops=bad)


@pytest.mark.parametrize("ok, kept, truncated", [(1, 1, 6), (40, 14, 0)])
def test_max_hops_at_the_ends_of_its_range_is_accepted(ok, kept, truncated):
    fp = failure_path(export_recording(), max_hops=ok)
    assert fp.hops[0].kind == "symptom"
    # The walk stops chasing values at max_hops + 4 hops.
    assert (len(fp.hops), fp.truncated) == (kept, truncated)


def test_an_output_symptom_starts_at_the_write_s_own_moment():
    fp = failure_path(export_recording(), {"kind": "output", "text": "exported 8"}, max_hops=40)
    assert fp.symptom == {"kind": "output", "path": EXPORT, "line": 26, "function": "main",
                          "ticks": 19, "description": "output 'exported 8'"}
    assert fp.notes == []
    assert fp.hops[0].source_text == '    print(f"exported {len(exported)} orders")'
    assert fp.hops[0].value == "exported=[1, 2, 3, 4, 6, 7, 8, 9]"


def test_an_output_symptom_names_text_the_recording_wrote():
    with pytest.raises(ValueError, match="no output write containing 'total: -3'"):
        failure_path(export_recording(), {"kind": "output", "text": "total: -3"})


def test_a_value_symptom_is_the_line_s_nth_execution_with_the_condition_that_led_there():
    fp = failure_path(export_recording(), {"kind": "value", "path": "src/main.py", "line": 17,
                                           "variable": "exported", "hit": 2}, max_hops=40)
    assert fp.symptom == {"kind": "value", "path": EXPORT, "line": 17, "ticks": 12,
                          "description": "exported=[1, 2, 3, 4]"}
    assert fp.notes == []
    control = [h for h in fp.hops if h.kind == "control"]
    # The values the condition had when it ran before that hit.
    assert [(h.line, h.function, h.source_text, h.value, h.because) for h in control] == [
        (16, "", "while number * size < len(items):",
         "number=1 size=5 items=[1, 2, 3, 4, 5, 6, 7, 8, 9, 1…",
         "the condition executed before this point in the same call")]
    assert [(h.line, h.function, h.because) for h in fp.hops if h.kind == "data"] == [
        (17, "", "exported ← exported.extend(page(items, number, size))"),
        (14, "", "exported ← []"),
        (10, "page", "page returned [1, 2, 3, 4] from here")]


def test_a_value_symptom_s_first_hit_is_the_default_and_values_after_a_check_stand_in():
    fp = failure_path(export_recording(), {"kind": "value", "path": EXPORT, "line": 17,
                                           "variable": "number"}, max_hops=40)
    assert (fp.symptom["ticks"], fp.symptom["description"]) == (7, "number=0")
    control = [h for h in fp.hops if h.kind == "control"]
    # The loop's first check has values only after it ran.
    assert [(h.line, h.value) for h in control] == [
        (16, "number=0 size=5 items=[1, 2, 3, 4, 5, 6, 7, 8, 9, 1…")]


def test_a_line_not_reached_that_many_times_is_refused():
    with pytest.raises(ValueError, match=r"main.py:17 is not reached 3 time\(s\)"):
        failure_path(export_recording(), {"kind": "value", "path": "main.py", "line": 17,
                                          "variable": "exported", "hit": 3})
    with pytest.raises(ValueError, match=r"other.py:3 is not reached 1 time\(s\)"):
        failure_path(export_recording(), {"kind": "value", "path": "other.py", "line": 3,
                                          "variable": "x"})


def test_a_value_symptom_on_a_name_that_is_not_a_local_says_so():
    fp = failure_path(export_recording(), {"kind": "value", "path": EXPORT, "line": 26,
                                           "variable": "report"}, max_hops=40)
    assert fp.symptom["description"] == "value of report"
    assert fp.notes == [
        "report is not a local at src/main.py:26; its origin may still resolve",
        "value origin of report: cannot resolve 'report' here"]
    assert [h.kind for h in fp.hops] == ["symptom", "call", "call"]


def test_a_recording_without_an_error_signal_is_refused():
    clean = export_recording(calls=[], events=[])
    with pytest.raises(ValueError, match="this recording has no error signal"):
        failure_path(clean)
    # The events unavailable, and no uncaught exception: still no symptom.
    with pytest.raises(ValueError, match="this recording has no error signal"):
        failure_path(export_recording(calls=None, events=None))


def test_failure_path_leaves_no_breakpoint_behind():
    value = {"kind": "value", "path": EXPORT, "line": 17, "variable": "number", "hit": 2}
    # The raise point, a value's nth hit, a traceback's line run back to.
    for trace, symptom in ((export_recording(), None), (export_recording(), value),
                           (mean_recording(), None)):
        failure_path(trace, symptom, max_hops=40)
        trace.goto_ticks(1)
        # The session is shared with exec_script: a later run is not stopped
        # by a breakpoint the walk set.
        with pytest.raises(StopIteration):
            trace.continue_forward()


# ---------------------------------------------------------------------------
# A Python program that fails with ZeroDivisionError in a helper module,
# recorded with an error event that carries the traceback.
# ---------------------------------------------------------------------------

APP, STATS = "/w/app.py", "/w/stats.py"
STATS_SOURCE = '''def mean(values):
    total = 0
    for v in values:
        total += v
    n = len(values)
    return total / n


def summarize(groups):
    out = {}
    for key, values in groups.items():
        if key:
            out[key] = mean(values)
    return out
'''
APP_SOURCE = '''from stats import summarize


def main():
    groups = {"a": [1, 2], "b": []}
    print(summarize(groups))


main()
'''
TRACEBACK = '''Traceback (most recent call last):
  File "/w/app.py", line 9, in <module>
    main()
  File "/w/app.py", line 6, in main
    print(summarize(groups))
  File "/w/stats.py", line 13, in summarize
    out[key] = mean(values)
  File "/w/stats.py", line 6, in mean
    return total / n
ZeroDivisionError: division by zero'''


def mean_recording(**changes):
    top = [("<__main__>", APP, 9), ("<toplevel>", APP, 1)]
    g = "{'a': [1, 2], 'b': []}"
    in_main = [("main", APP, 6)] + top
    in_sum = [("summarize", STATS, 13)] + in_main
    rows = [  # ticks, path, function, line, callers, locals
        (1, APP, "main", 5, top, {}),
        (2, APP, "main", 6, top, {"groups": g}),
        (3, STATS, "summarize", 10, in_main, {"groups": g}),
        (4, STATS, "summarize", 11, in_main, {"groups": g, "out": "{}"}),
        (5, STATS, "summarize", 12, in_main, {"groups": g, "out": "{}", "key": "'a'",
                                              "values": "[1, 2]"}),
        (6, STATS, "summarize", 13, in_main, {"groups": g, "out": "{}", "key": "'a'",
                                              "values": "[1, 2]"}),
        (7, STATS, "mean", 2, in_sum, {"values": "[1, 2]"}),
        (8, STATS, "mean", 3, in_sum, {"values": "[1, 2]", "total": "0"}),
        (9, STATS, "mean", 5, in_sum, {"values": "[1, 2]", "total": "3"}),
        (10, STATS, "mean", 6, in_sum, {"values": "[1, 2]", "total": "3", "n": "2"}),
        (11, STATS, "summarize", 11, in_main, {"groups": g, "out": "{'a': 1.5}",
                                               "key": "'a'", "values": "[1, 2]"}),
        (12, STATS, "summarize", 12, in_main, {"groups": g, "out": "{'a': 1.5}",
                                               "key": "'b'", "values": "[]"}),
        (13, STATS, "summarize", 13, in_main, {"groups": g, "out": "{'a': 1.5}",
                                               "key": "'b'", "values": "[]"}),
        (14, STATS, "mean", 2, in_sum, {"values": "[]"}),
        (15, STATS, "mean", 3, in_sum, {"values": "[]", "total": "0"}),
        (16, STATS, "mean", 5, in_sum, {"values": "[]", "total": "0"}),
        (17, STATS, "mean", 6, in_sum, {"values": "[]", "total": "0", "n": "0"}),
        # Unwinding: the exception passes back through main's call line.
        (18, APP, "main", 6, top, {"groups": g}),
    ]
    steps = [Step(t, p, ln, [(fn, p, ln)] + callers, loc)
             for t, p, fn, ln, callers, loc in rows]
    events = [Event("error", TRACEBACK, None, ticks=18, content=TRACEBACK)]
    flows = [flow(STATS, [(14, 2, {"values": "[]"}, {"values": "[]", "total": "0"}),
                          (15, 3, {"values": "[]", "total": "0"}, {}),
                          (16, 5, {"values": "[]", "total": "0"}, {}),
                          (17, 6, {}, {})])]
    chains = {
        ("total", 17): chain([hop("literal", "total", "0", STATS, 2, "    total = 0", 15,
                                  conf=1.0)], "literal", "0", "mean", "    total = 0", conf=1.0),
        ("n", 17): chain(
            [hop("computational", "n", "len(values)", STATS, 5, "    n = len(values)", 17,
                 operands=[("len", "<built-in function len>", 16), ("values", "[]", 16)],
                 var="values"),
             hop("parameterPass", "", "values", STATS, 1, "def mean(values):", 14,
                 conf=0.95, var="values", into=("summarize", "mean")),
             hop("indexAccess", "values", "groups.items()", STATS, 11,
                 "    for key, values in groups.items():", 12, conf=0.7, var="groups")],
            "parameterAtRecordStart", "groups", None, None, conf=0.0),
    }
    args = dict(sources={STATS: STATS_SOURCE, APP: APP_SOURCE}, steps=steps,
                calls=[], events=events, flows=flows, chains=chains)
    args.update(changes)
    return Recording(**args)


def test_an_error_event_s_traceback_names_the_failing_line_reached_by_running_back():
    fp = failure_path(mean_recording(), max_hops=40)
    # The error event was written after the exception unwound; the walk runs
    # back from it to the last execution of the line its traceback names.
    assert fp.symptom == {"kind": "error", "path": STATS, "line": 6, "function": "mean",
                          "ticks": 17, "description": "ZeroDivisionError: division by zero"}
    assert fp.notes == []
    assert summary(fp) == [
        (0, "symptom", 6, "mean", "total=0 n=0"),
        (1, "control", 3, "mean", "values=[]"),
        (2, "data", 2, "", None),
        (3, "root", 2, "mean", None),
        (4, "data", 5, "", None),
        (5, "data", 1, "mean", None),
        (6, "data", 11, "", None),
        (7, "root", 11, "", None),
        (8, "call", 13, "summarize", None),
        (9, "call", 6, "main", None),
        (10, "call", 9, "<__main__>", None),
        (11, "call", 1, "<toplevel>", None),
    ]
    h = fp.hops
    assert (h[1].source_text, h[1].because) == (
        "for v in values:", "the condition executed before this point in the same call")
    assert (h[2].because, h[2].origin_kind, h[2].confidence) == ("total ← 0", "literal", 1.0)
    assert h[3].because == "the chain of total ends at a literal: 0"
    # Code values (functions, classes, modules) are not data operands.
    assert h[4].because == "n ← len(values) (operands: values=[])"
    # A hop without a target is named after the previous hop's source
    # variable; a parameter pass is in the function it passed into.
    assert (h[5].variable, h[5].because, h[5].confidence) == ("values", "values ← values", 0.95)
    assert (h[5].origin_kind, h[5].source_text) == ("parameterPass", "def mean(values):")
    assert (h[6].variable, h[6].because) == ("values", "values ← groups.items()")
    assert (h[7].origin_kind, h[7].variable, h[7].confidence) == (
        "parameterAtRecordStart", "n", 0.0)
    assert (h[7].source_text, h[7].because) == (
        "    for key, values in groups.items():",
        "the chain of n ends at a parameterAtRecordStart: groups")
    assert [(x.path, x.source_text, x.because) for x in h[8:]] == [
        (STATS, "out[key] = mean(values)", "summarize called mean"),
        (APP, "print(summarize(groups))", "main called summarize"),
        (APP, "main()", "<__main__> called main"),
        (APP, "from stats import summarize", "<toplevel> called <__main__>")]
    assert fp.root_candidates == [3, 7, 4]
    assert all(0.0 <= x.confidence <= 1.0 for x in h)


def test_an_error_event_without_a_moment_is_placed_at_the_line_s_first_execution():
    ev = Event("error", TRACEBACK, None, ticks=0, content=TRACEBACK)
    fp = failure_path(mean_recording(events=[ev]), max_hops=40)
    assert (fp.symptom["path"], fp.symptom["line"], fp.symptom["ticks"]) == (STATS, 6, 10)
    assert fp.hops[0].value == "total=3 n=2"
    assert not any(n.startswith("could not run back") for n in fp.notes)


def test_an_error_event_with_no_location_moment_or_named_file_has_no_symptom_line():
    # Nothing places this error: the event has no location and no moment,
    # and its text names no recorded file. Its line stays 0, the package's
    # "unknown line", and the walk does not invent a first line.
    ev = Event("error", "fatal: out of memory\n", None, ticks=0, content="fatal: out of memory\n")
    fp = failure_path(mean_recording(events=[ev]), max_hops=40)
    assert (fp.symptom["path"], fp.symptom["line"], fp.symptom["ticks"]) == ("", 0, None)
    assert (fp.hops[0].path, fp.hops[0].line, fp.hops[0].source_text) == ("", 0, "")
    assert fp.symptom["description"] == "fatal: out of memory"


def test_a_failing_line_the_recording_never_ran_back_to_is_noted_at_the_write_s_moment():
    # The traceback names stats.py:4, which this run never executed.
    text = TRACEBACK.replace('line 6, in mean\n    return total / n',
                             'line 4, in mean\n    total += v')
    ev = Event("error", text, None, ticks=18, content=text)
    fp = failure_path(mean_recording(events=[ev]), max_hops=40)
    assert fp.symptom == {"kind": "error", "path": STATS, "line": 4, "function": "mean",
                          "ticks": 18, "description": "ZeroDivisionError: division by zero"}
    assert fp.notes[0] == ("could not run back to the failing line; the symptom is the "
                           "write's own moment")
    assert fp.hops[0].source_text == "        total += v"


def test_a_write_without_a_line_is_placed_at_its_own_moment():
    ev = Event("stderr", "Error: 2 orders were not exported\n", Location(EXPORT, 0), ticks=19,
               content="Error: 2 orders were not exported\n")
    fp = failure_path(export_recording(events=[ev]), max_hops=40)
    assert fp.symptom == {"kind": "error", "path": EXPORT, "line": 26, "function": "main",
                          "ticks": 19, "description": "Error: 2 orders were not exported"}
    assert fp.notes[0] == ("could not run back to the failing line; the symptom is the "
                           "write's own moment")


def test_a_condition_the_value_trace_has_no_values_for_shows_none():
    quiet = [flow(STATS, [(14, 2, {}, {}), (15, 3, {}, {}), (16, 5, {}, {}), (17, 6, {}, {})])]
    fp = failure_path(mean_recording(flows=quiet), max_hops=40)
    # Values "as they were then" are unknown; today's values would mislead.
    assert [(h.kind, h.line, h.value) for h in fp.hops[:2]] == [
        ("symptom", 6, "total=0 n=0"), ("control", 3, None)]


def test_the_nth_error_signal_is_chosen_by_index():
    first = Event("stderr", "Error: group 'c' is empty\n", Location(APP, 6), ticks=2,
                  content="Error: group 'c' is empty\n")
    trace = mean_recording(events=[first, Event("stderr", TRACEBACK, None, ticks=18,
                                                content=TRACEBACK)])
    fp = failure_path(trace, {"kind": "error", "index": 1}, max_hops=40)
    assert (fp.symptom["path"], fp.symptom["line"], fp.symptom["ticks"]) == (STATS, 6, 17)
    fp0 = failure_path(trace, max_hops=40)
    assert fp0.symptom == {"kind": "error", "path": APP, "line": 6, "function": "main",
                           "ticks": 2, "description": "Error: group 'c' is empty"}
    with pytest.raises(ValueError, match=r"symptom index 2: the recording has 2 error "
                                         r"signal\(s\)"):
        failure_path(trace, {"kind": "error", "index": 2})


def test_an_error_event_is_the_symptom_even_when_the_call_trace_shows_an_exception():
    calls = [call("<toplevel>", APP, 1, 0, 1, "division by zero", raw=True),
             call("main", APP, 4, 1, 1, "division by zero", raw=True)]
    fp = failure_path(mean_recording(calls=calls), max_hops=40)
    assert fp.symptom["description"] == "ZeroDivisionError: division by zero"
    assert (fp.symptom["line"], fp.symptom["ticks"]) == (6, 17)


# ---------------------------------------------------------------------------
# A top-level script; its failing assertion sits under an else, after a
# nested if and a blank line. The recording has no value trace for module
# code, so the control hop is the nearest enclosing condition in the source.
# ---------------------------------------------------------------------------

CHECK = "/w/check.py"
CHECK_SOURCE = '''for order in [10, 15, 20]:
    if order > 100:
        print("large order", order)
    else:
        if order == 10:
            print("first order")

        assert order % 10 == 0, f"odd order {order}"
'''


def check_recording(**changes):
    def at(line, values):
        return [("<__main__>", CHECK, line), ("<toplevel>", CHECK, 1)], values
    rows = [(1, 1, {}), (2, 2, {"order": "10"}), (3, 5, {"order": "10"}),
            (4, 6, {"order": "10"}), (5, 8, {"order": "10"}), (6, 1, {"order": "10"}),
            (7, 2, {"order": "15"}), (8, 5, {"order": "15"}), (9, 8, {"order": "15"})]
    steps = [Step(t, CHECK, ln, *at(ln, values)) for t, ln, values in rows]
    calls = [call("<toplevel>", CHECK, 1, 0, 1, "odd order 15", raw=True),
             call("<__main__>", CHECK, 1, 1, 1, "odd order 15", raw=True)]
    events = [Event("stdout", "first order\n", Location(CHECK, 6), ticks=4,
                    content="first order\n")]
    chains = {("order", 9): chain(
        [hop("indexAccess", "order", "[10, 15, 20]", CHECK, 1, "for order in [10, 15, 20]:",
             7, conf=None)], "literal", "[10, 15, 20]", "<__main__>")}
    args = dict(sources={CHECK: CHECK_SOURCE}, steps=steps, calls=calls, events=events,
                chains=chains)
    args.update(changes)
    return Recording(**args)


def test_a_script_s_failure_is_led_to_by_its_enclosing_loop_in_the_source():
    fp = failure_path(check_recording(), max_hops=40)
    assert fp.symptom == {"kind": "error", "path": CHECK, "line": 8, "function": "<__main__>",
                          "ticks": 9, "description": "uncaught exception in <__main__>: "
                                                     "odd order 15"}
    assert summary(fp) == [
        (0, "symptom", 8, "<__main__>", "order=15"),
        (1, "control", 1, "<__main__>", "order=15"),
        (2, "data", 1, "", None),
        (3, "root", 1, "<__main__>", None),
        (4, "call", 1, "<toplevel>", None),
    ]
    h = fp.hops
    assert h[0].source_text == '        assert order % 10 == 0, f"odd order {order}"'
    assert (h[1].source_text, h[1].because) == (
        "for order in [10, 15, 20]:", "the nearest enclosing condition in the source")
    assert (h[4].source_text, h[4].because) == (
        "for order in [10, 15, 20]:", "<toplevel> called <__main__>")
    # A condition on the symptom's own variable is a root candidate.
    assert fp.root_candidates == [1, 3]
    # A hop the backend gave no confidence counts as none.
    assert (h[2].confidence, h[3].confidence) == (0.0, 0.9)
    assert fp.notes == []


def test_a_tight_budget_keeps_the_best_root_candidate_even_when_it_is_the_first_hop():
    fp = failure_path(check_recording(), max_hops=2)
    assert [(h.index, h.kind, h.line) for h in fp.hops] == [(0, "symptom", 8), (1, "control", 1)]
    assert (fp.root_candidates, fp.truncated) == ([1], 3)


def test_a_condition_with_no_values_in_the_source_shows_none_when_locals_are_unavailable():
    trace = check_recording()
    trace._steps[-1] = trace._steps[-1]._replace(locals=None)
    fp = failure_path(trace, max_hops=40)
    assert [(h.kind, h.value) for h in fp.hops][:2] == [("symptom", None), ("control", None)]


def test_a_symptom_without_frames_is_named_after_the_raising_call():
    trace = check_recording()
    trace._steps = [s._replace(frames=None) for s in trace._steps]
    fp = failure_path(trace, max_hops=40)
    # The stack is unavailable, so the call trace names the function, and
    # the raise point is the call's own moment.
    assert (fp.symptom["function"], fp.symptom["line"], fp.symptom["ticks"]) == (
        "<__main__>", 1, 1)
    assert [h.kind for h in fp.hops if h.kind == "call"] == []


def test_a_script_whose_main_raises_is_found_from_the_call_trace_alone():
    # The program's only frame under the recorder's toplevel: the uncaught
    # exception is the Raw return of both.
    fp = failure_path(check_recording(events=[]), max_hops=40)
    assert fp.symptom["line"] == 8
    # An index past the only error there is refused.
    with pytest.raises(ValueError, match="this recording has no error signal"):
        failure_path(check_recording(events=[]), {"kind": "error", "index": 1})


# ---------------------------------------------------------------------------
# Descents: a computed price whose callee's return line calls another
# function, followed by a sibling call to that same function.
# ---------------------------------------------------------------------------

PRICE = "/w/price.py"
PRICE_SOURCE = '''def base(item):
    return item["qty"] * item["unit"]


def price(item):
    return base(item) * 2


def main():
    a = {"qty": 2, "unit": 5}
    total = price(a)
    shipping = base({"qty": 1, "unit": 7})
    assert total + shipping == 25, f"total {total + shipping}"


main()
'''


def price_recording(**changes):
    top = [("<__main__>", PRICE, 16), ("<toplevel>", PRICE, 1)]
    a, b = "{'qty': 2, 'unit': 5}", "{'qty': 1, 'unit': 7}"
    rows = [  # ticks, function, line, callers, locals
        (1, "main", 10, [], {}),
        (2, "main", 11, [], {"a": a}),
        (3, "price", 6, [("main", PRICE, 11)], {"item": a}),
        (4, "base", 2, [("price", PRICE, 6), ("main", PRICE, 11)], {"item": a}),
        (5, "main", 12, [], {"a": a, "total": "20"}),
        (6, "base", 2, [("main", PRICE, 12)], {"item": b}),
        (7, "main", 13, [], {"a": a, "total": "20", "shipping": "7"}),
    ]
    steps = [Step(t, PRICE, ln, [(fn, PRICE, ln)] + callers + top, loc)
             for t, fn, ln, callers, loc in rows]
    msg = "total 27"
    calls = [call("<toplevel>", PRICE, 1, 0, 1, msg, raw=True),
             call("<__main__>", PRICE, 1, 1, 1, msg, raw=True),
             call("main", PRICE, 9, 2, 1, msg, raw=True),
             call("price", PRICE, 5, 3, 3, "20"),
             call("base", PRICE, 1, 4, 4, "10"),
             call("base", PRICE, 1, 3, 6, "7")]
    chains = {
        ("total", 7): chain([hop("functionCall", "total", "price(a)", PRICE, 11,
                                 "    total = price(a)", 5)], "computational", "price(a)",
                            "main"),
        ("shipping", 7): chain([hop("functionCall", "shipping", 'base({"qty": 1, "unit": 7})',
                                    PRICE, 12, '    shipping = base({"qty": 1, "unit": 7})', 7)],
                               "computational", "base(...)", "main"),
    }
    args = dict(sources={PRICE: PRICE_SOURCE}, steps=steps, calls=calls, chains=chains)
    args.update(changes)
    return Recording(**args)


def test_a_descent_follows_the_call_on_a_return_line_inside_the_callee():
    fp = failure_path(price_recording(), max_hops=40)
    data = [(h.line, h.function, h.because, h.value) for h in fp.hops
            if h.kind == "data" and h.origin_kind == "returnCapture"]
    # price's return line calls base; the descent follows that call, not the
    # later call to base that main makes after price returned.
    assert data == [
        (6, "price", "price returned 20 from here", "item={'qty': 2, 'unit': 5}"),
        (2, "base", "base returned 10 from here", "item={'qty': 2, 'unit': 5}"),
    ]
    assert fp.root_candidates[:2] == [6, 5]


def test_a_chain_without_hops_ends_at_the_symptom_once_per_kind_of_end():
    hopless = {
        ("total", 7): chain([], "parameterAtRecordStart", "total", "main",
                            "    total = price(a)", conf=0.5),
        ("shipping", 7): chain([], "parameterAtRecordStart", "shipping", conf=0.25),
    }
    fp = failure_path(price_recording(chains=hopless), max_hops=40)
    roots = [(h.index, h.path, h.line, h.function, h.source_text, h.because, h.confidence)
             for h in fp.hops if h.kind == "root"]
    assert roots == [(1, PRICE, 13, "main", "    total = price(a)",
                      "the chain of total ends at a parameterAtRecordStart: total", 0.5)]
    hopless[("shipping", 7)] = chain([], "readFromExternal", "input()", conf=0.25)
    fp = failure_path(price_recording(chains=hopless), max_hops=40)
    roots = [(h.index, h.path, h.line, h.function, h.source_text, h.because, h.confidence)
             for h in fp.hops if h.kind == "root"]
    assert roots[1:] == [(2, PRICE, 13, "", "",
                          "the chain of shipping ends at a readFromExternal: input()", 0.25)]
    assert [h.kind for h in fp.hops] == ["symptom", "root", "root", "call", "call"]


def test_a_caller_without_a_name_is_named_after_the_function_it_called():
    trace = check_recording()
    trace._steps[-1] = trace._steps[-1]._replace(frames=[("<__main__>", CHECK, 8),
                                                         ("", CHECK, 1)])
    fp = failure_path(trace, max_hops=40)
    assert [(h.line, h.function, h.because) for h in fp.hops if h.kind == "call"] == [
        (1, "", "the caller of <__main__>")]


def test_a_caller_frame_without_a_location_has_no_source_text():
    trace = check_recording()
    trace._steps[-1] = trace._steps[-1]._replace(frames=[("<__main__>", CHECK, 8),
                                                         ("<toplevel>", "", 0)])
    fp = failure_path(trace, max_hops=40)
    assert [(h.path, h.line, h.source_text, h.because) for h in fp.hops
            if h.kind == "call"] == [("", 0, "", "<toplevel> called <__main__>")]


# ---------------------------------------------------------------------------
# Which hops are followed into a callee: a value a call produced (by its
# origin kind) and only that, under any spelling of the callee's name.
# ---------------------------------------------------------------------------

OFFER = "/w/offer.py"
OFFER_SOURCE = '''def rank(offers):
    ranked = offers[:]
    return ranked


def best_offer(offers):
    ranked = rank(offers)
    best = ranked[0]
    return best


def main():
    offer = best_offer([10, 20, 30])
    assert offer == 30, f"best offer {offer}"


main()
'''


def offer_recording(kind="functionCall", rank_name="rank", **changes):
    top = [("<__main__>", OFFER, 17), ("<toplevel>", OFFER, 1)]
    o = "[10, 20, 30]"
    rows = [
        (1, "main", 13, [], {}),
        (2, "best_offer", 7, [("main", OFFER, 13)], {"offers": o}),
        (3, "rank", 2, [("best_offer", OFFER, 7), ("main", OFFER, 13)], {"offers": o}),
        (4, "rank", 3, [("best_offer", OFFER, 7), ("main", OFFER, 13)],
         {"offers": o, "ranked": "[10, 20, 30]"}),
        (5, "best_offer", 8, [("main", OFFER, 13)], {"offers": o, "ranked": "[10, 20, 30]"}),
        (6, "best_offer", 9, [("main", OFFER, 13)],
         {"offers": o, "ranked": "[10, 20, 30]", "best": "10"}),
        (7, "main", 14, [], {"offer": "10"}),
    ]
    steps = [Step(t, OFFER, ln, [(fn, OFFER, ln)] + callers + top, loc)
             for t, fn, ln, callers, loc in rows]
    calls = [call("<toplevel>", OFFER, 1, 0, 1, "best offer 10", raw=True),
             call("<__main__>", OFFER, 1, 1, 1, "best offer 10", raw=True),
             call("main", OFFER, 12, 2, 1, "best offer 10", raw=True),
             call("best_offer", OFFER, 6, 3, 2, "10"),
             call(rank_name, OFFER, 1, 4, 3, "[10, 20, 30]")]
    chains = {
        ("offer", 7): chain([hop(kind, "offer", "best_offer([10, 20, 30])", OFFER, 13,
                                 "    offer = best_offer([10, 20, 30])", 7)],
                            "computational", "best_offer([10, 20, 30])", "main"),
        # At best_offer's `return best`: best is the first of what rank returned.
        ("best", 6): chain(
            [hop("indexAccess", "", "ranked[0]", OFFER, 8, "    best = ranked[0]", 6,
                 var="ranked"),
             hop("functionCall", "ranked", "rank(offers)", OFFER, 7, "    ranked = rank(offers)",
                 5, conf=None)],
            "computational", "rank(offers)", "best_offer"),
        # At rank's `return ranked`: a copy, no call to follow.
        ("ranked", 4): chain([hop("computational", "ranked", "offers[:]", OFFER, 2,
                                  "    ranked = offers[:]", 4, conf=0.95)],
                             "parameterAtRecordStart", "offers", "rank"),
    }
    args = dict(sources={OFFER: OFFER_SOURCE}, steps=steps, calls=calls, chains=chains)
    args.update(changes)
    return Recording(**args)


@pytest.mark.parametrize("kind", ["functionCall", "computational", "returnCapture",
                                  "functionReturn"])
@pytest.mark.parametrize("rank_name", ["rank", "Offers.rank", "offers::rank"])
def test_a_value_a_call_produced_is_followed_into_the_callees_return_statements(kind,
                                                                                 rank_name):
    fp = failure_path(offer_recording(kind, rank_name), max_hops=40)
    descended = [(h.line, h.function, h.variable, h.because) for h in fp.hops[3:]
                 if h.kind == "data"]
    assert descended == [
        (9, "best_offer", None, "best_offer returned 10 from here"),
        (8, "best_offer", "best", "best ← ranked[0]"),
        (7, "best_offer", "ranked", "ranked ← rank(offers)"),
        (3, rank_name, None, f"{rank_name} returned [10, 20, 30] from here"),
        (2, rank_name, "ranked", "ranked ← offers[:]"),
    ]
    assert [h.confidence for h in fp.hops[3:6]] == [0.8, 0.9, 0.0]


@pytest.mark.parametrize("kind", ["trivialCopy", "parameterPass", "literal", "indexAccess"])
def test_a_value_no_call_produced_is_not_followed_into_a_callee(kind):
    fp = failure_path(offer_recording(kind), max_hops=40)
    assert [h.kind for h in fp.hops] == ["symptom", "data", "root", "call", "call"]


def test_a_call_trace_the_recording_cannot_give_is_noted_and_the_walk_goes_on():
    fp = failure_path(offer_recording(), {"kind": "value", "path": OFFER, "line": 14,
                                          "variable": "offer"}, max_hops=40)
    assert [h.kind for h in fp.hops].count("data") == 6
    trace = offer_recording(calls=None)
    fp = failure_path(trace, {"kind": "value", "path": OFFER, "line": 14, "variable": "offer"},
                      max_hops=40)
    assert fp.notes == ["call trace unavailable for return descent: call trace unavailable"]
    assert [h.kind for h in fp.hops] == ["symptom", "data", "root", "call", "call"]


def test_a_call_the_trace_cannot_move_to_is_not_descended():
    fp = failure_path(offer_recording(refused={2}), max_hops=40)
    assert [h.kind for h in fp.hops] == ["symptom", "data", "root", "call", "call"]


# ---------------------------------------------------------------------------
# Truncated and failing origin chains.
# ---------------------------------------------------------------------------


def long_chain_recording(length):
    """`x0 = 1; x1 = x0; ...`: the chain of the last copy is ``length`` hops."""
    path = "/w/copies.py"
    source = "x0 = 1\n" + "".join(f"x{i} = x{i - 1}\n" for i in range(1, length + 1)) + \
        f"assert x{length} == 2\n"
    last = length + 2
    steps = [Step(t, path, t, [("<__main__>", path, t)], {f"x{length}": "1"})
             for t in range(1, last + 1)]
    hops = [hop("trivialCopy", f"x{i}", f"x{i - 1}", path, i + 1, f"x{i} = x{i - 1}", i + 1)
            for i in range(length, 0, -1)]
    chains = {(f"x{length}", last): chain(hops, "literal", "1", "<__main__>")}
    events = [Event("stderr", "AssertionError\n", Location(path, last), ticks=last,
                    content="Traceback (most recent call last):\nAssertionError\n")]
    return Recording({path: source}, steps, events=events, chains=chains)


def test_an_origin_chain_is_asked_for_at_most_16_hops_and_its_truncation_is_noted():
    fp = failure_path(long_chain_recording(17), max_hops=40)
    assert [h.kind for h in fp.hops].count("data") == 16
    assert "the origin chain of x17 was truncated at 16 hops" in fp.notes
    fp = failure_path(long_chain_recording(16), max_hops=40)
    assert [h.kind for h in fp.hops].count("data") == 16
    assert fp.notes == []


def test_a_short_hop_budget_asks_for_a_short_chain():
    fp = failure_path(long_chain_recording(6), max_hops=3)
    assert "the origin chain of x6 was truncated at 3 hops" in fp.notes
    root = [h for h in fp.hops if h.kind == "root"]
    assert [(h.origin_kind, h.because) for h in root] == [
        ("depthLimit", "the chain of x6 ends at a depthLimit: ")]


# ---------------------------------------------------------------------------
# Two copies of one value: their chains meet at the computation in another
# file, under a condition there. The backend's chains stop at its own budget.
# ---------------------------------------------------------------------------

COPIES, SCALE = "/w/copies.py", "/w/scale.py"
COPIES_SOURCE = '''from scale import scale

base = 2
a = scale(base, 3)
b = a
c = a
assert b + c == 10, f"b + c = {b + c}"
'''
SCALE_SOURCE = '''def scale(v, factor):
    if factor > 1:
        v = v * factor
    return v
'''


def copies_recording():
    top = [("<toplevel>", COPIES, 1)]

    def main(line):
        return [("<__main__>", COPIES, line)] + top

    def inside(line):
        return [("scale", SCALE, line), ("<__main__>", COPIES, 4)] + top
    steps = [Step(1, COPIES, 3, main(3), {}), Step(2, COPIES, 4, main(4), {"base": "2"}),
             Step(3, SCALE, 2, inside(2), {"v": "2", "factor": "3"}),
             Step(4, SCALE, 3, inside(3), {"v": "2", "factor": "3"}),
             Step(5, SCALE, 4, inside(4), {"v": "6", "factor": "3"}),
             Step(6, COPIES, 5, main(5), {"base": "2", "a": "6"}),
             Step(7, COPIES, 6, main(6), {"base": "2", "a": "6", "b": "6"}),
             Step(8, COPIES, 7, main(7), {"base": "2", "a": "6", "b": "6", "c": "6"})]
    computed = hop("computational", "a", "v * factor", SCALE, 3, "        v = v * factor", 4,
                   operands=[("v", "2", 3), ("factor", "3", 3)], into=("<__main__>", "scale"))
    chains = {
        ("b", 8): chain([hop("trivialCopy", "b", "a", COPIES, 5, "b = a", 6), computed],
                        "outOfBudget", "v * factor"),
        ("c", 8): chain([hop("trivialCopy", "c", "a", COPIES, 6, "c = a", 7), computed],
                        "outOfBudget", "v * factor"),
    }
    calls = [call("<toplevel>", COPIES, 1, 0, 1), call("<__main__>", COPIES, 1, 1, 1),
             call("scale", SCALE, 1, 2, 3, "6")]
    events = [Event("error", "AssertionError: b + c = 12", Location(COPIES, 7), ticks=8,
                    content="AssertionError: b + c = 12")]
    return Recording({COPIES: COPIES_SOURCE, SCALE: SCALE_SOURCE}, steps, calls=calls,
                     events=events, chains=chains)


def test_chains_that_meet_list_the_meeting_point_once_with_its_enclosing_condition():
    fp = failure_path(copies_recording(), max_hops=40)
    assert fp.symptom == {"kind": "error", "path": COPIES, "line": 7, "function": "<__main__>",
                          "ticks": 8, "description": "AssertionError: b + c = 12"}
    assert [(h.kind, h.path, h.line, h.function, h.because) for h in fp.hops] == [
        ("symptom", COPIES, 7, "<__main__>", "AssertionError: b + c = 12"),
        ("data", COPIES, 5, "", "b ← a"),
        ("data", SCALE, 3, "scale", "a ← v * factor (operands: v=2 factor=3)"),
        # The other file's condition, from its source: no value trace there.
        ("control", SCALE, 2, "scale", "the nearest enclosing condition in the source"),
        ("root", SCALE, 3, "scale", "the chain of b ends at a outOfBudget: v * factor"),
        ("data", COPIES, 6, "", "c ← a"),
        ("root", COPIES, 6, "", "the chain of c ends at a outOfBudget: v * factor"),
        ("call", COPIES, 1, "<toplevel>", "<toplevel> called <__main__>"),
    ]
    assert (fp.hops[3].source_text, fp.hops[3].value) == ("if factor > 1:", None)
    assert fp.hops[0].value == "b=6 c=6"
    # A chain that stopped at the backend's budget is not continued from its
    # operands: only a computation is.
    assert fp.notes == []


def test_an_accumulator_s_own_earlier_value_is_not_chased_again():
    path = "/w/sum.py"
    source = "total = 0\nfor v in [1, 2]:\n    total = total + v\nassert total == 4\n"
    rows = [(1, 1, {}), (2, 2, {"total": "0"}), (3, 3, {"total": "0", "v": "1"}),
            (4, 2, {"total": "1", "v": "1"}), (5, 3, {"total": "1", "v": "2"}),
            (6, 4, {"total": "3", "v": "2"})]
    steps = [Step(t, path, ln, [("<__main__>", path, ln)], values) for t, ln, values in rows]
    chains = {
        ("total", 6): chain([hop("computational", "total", "total + v", path, 3,
                                 "    total = total + v", 5,
                                 operands=[("total", "1", 3), ("v", "2", 4)])],
                            "computational", "total + v"),
        ("v", 4): chain([hop("indexAccess", "v", "[1, 2]", path, 2, "for v in [1, 2]:", 4)],
                        "literal", "[1, 2]"),
    }
    events = [Event("error", "AssertionError", Location(path, 4), ticks=6,
                    content="AssertionError")]
    fp = failure_path(Recording({path: source}, steps, events=events, chains=chains),
                      max_hops=40)
    # The computation's operands are chased, except the symptom's own variable.
    assert [(h.kind, h.line, h.variable) for h in fp.hops] == [
        ("symptom", 4, None), ("data", 3, "total"), ("control", 2, None),
        ("root", 3, "total"), ("data", 2, "v"), ("root", 2, "v")]
    assert fp.notes == []
