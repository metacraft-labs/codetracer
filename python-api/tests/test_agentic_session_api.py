"""Comprehensive unit tests for the Agentic Python API expansion.

Covers every surface specified in
``codetracer-specs/spec/Agent-Tooling/Agentic-Python-API.md``:

- Multi-process ``open_session`` / ``Session`` (role indexing, active switching, context manager)
- Strict lazy paging (``Page[T]``, ``MAX_PAGE_COUNT=200``, ``next_page()``)
- Correlations & ``undelivered()`` (1:1 + 1:N multicast ``jump_to_sender`` / ``jump_to_receiver``)
- Windowed Sequence Diagram (``ct/sequence-diagram-load``, ``.to_mermaid()``, token-budgeted ``.to_table()``)
- Purely in-memory patch-anchored markers & tracepoints + ``AnchorDriftError`` hints
- Unified Chronology (``ct/event-load`` presets + fluent ``.goto()``)
- Value History (``ct/load-history`` + ``RefusalError`` code 6206 + fluent ``.goto()``)
- Cross-process ``t.origin(..., cross_process=True)`` + ``CorrelationTransition`` + cross-role ``.goto()``
- Macro expansions, generated code sourcemaps, and branch coverage
- Live collaborative UI handoff (``s.present_in_ui``)
- Automated ``.pyi`` stub vs runtime symbol & parameter parity
"""

from __future__ import annotations

import ast
import inspect
import math
from pathlib import Path
from typing import Any, Callable

import pytest

import codetracer
from codetracer import (
    AnchorDiagnostic,
    AnchorDriftError,
    BranchCoverage,
    ChronologyEvent,
    Communication,
    CorrelationTransition,
    GeneratedCodeView,
    HandoffReceipt,
    Location,
    MacroExpansion,
    MAX_PAGE_COUNT,
    NavigationError,
    OriginChain,
    Page,
    PatchApplyResult,
    RefusalError,
    SequenceWindow,
    Session,
    Trace,
    TraceError,
    TraceNotFoundError,
    ValueChange,
    open_session,
)
import codetracer.session as session_mod


# ---------------------------------------------------------------------------
# Mock DAP DaemonConnection
# ---------------------------------------------------------------------------


class MockDaemonConnection:
    """In-memory mock of ``DaemonConnection`` capturing sent DAP requests."""

    def __init__(
        self,
        responder: Callable[[str, dict[str, Any]], dict[str, Any]],
    ) -> None:
        self._responder = responder
        self.sent: list[tuple[str, dict[str, Any]]] = []
        self.connected = False
        self.closed = False

    def connect(self) -> None:
        self.connected = True

    def close(self) -> None:
        self.closed = True

    def send_request(
        self, command: str, arguments: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        args = dict(arguments or {})
        self.sent.append((command, args))
        return self._responder(command, args)


def _sample_participants() -> list[dict[str, Any]]:
    return [
        {
            "index": 0,
            "processId": "p-api",
            "label": "api",
            "language": "python",
            "role": "api",
            "edgeCount": 3,
        },
        {
            "index": 1,
            "processId": "p-worker-a",
            "label": "worker-a",
            "language": "rust",
            "role": "worker-a",
            "edgeCount": 2,
        },
        {
            "index": 2,
            "processId": "p-worker-b",
            "label": "worker-b",
            "language": "nim",
            "role": "worker-b",
            "edgeCount": 1,
        },
    ]


def _sample_edges() -> list[dict[str, Any]]:
    return [
        {
            "index": 0,
            "kind": "matched",
            "deliveryState": "delivered",
            "topic": "http",
            "label": "POST /orders",
            "key": "req-101",
            "fromParticipant": 0,
            "toParticipants": [1],
            "sourceJump": {
                "processId": "p-api",
                "tick": 1000,
                "stepId": 10,
                "sourcePath": "src/api.py",
                "sourceLine": 42,
            },
            "targetJumps": [
                {
                    "processId": "p-worker-a",
                    "tick": 1200,
                    "stepId": 14,
                    "sourcePath": "src/worker.rs",
                    "sourceLine": 88,
                }
            ],
            "latencyUs": 450,
            "isFuture": False,
        },
        {
            "index": 1,
            "kind": "multicast",
            "deliveryState": "delivered",
            "topic": "gossipsub",
            "label": "block#912",
            "key": "blk-912",
            "fromParticipant": 0,
            "toParticipants": [1, 2],
            "sourceJump": {
                "processId": "p-api",
                "tick": 2000,
                "stepId": 25,
                "sourcePath": "src/gossip.py",
                "sourceLine": 19,
            },
            "targetJumps": [
                {
                    "processId": "p-worker-a",
                    "tick": 2150,
                    "stepId": 30,
                    "sourcePath": "src/worker.rs",
                    "sourceLine": 112,
                },
                {
                    "processId": "p-worker-b",
                    "tick": 2190,
                    "stepId": 33,
                    "sourcePath": "src/peer.nim",
                    "sourceLine": 77,
                },
            ],
            "latencyUs": 810,
            "isFuture": False,
        },
        {
            "index": 2,
            "kind": "unmatched",
            "deliveryState": "undelivered",
            "topic": "gossipsub",
            "label": "block#913: dropped",
            "key": "blk-913",
            "fromParticipant": 0,
            "toParticipants": [],
            "sourceJump": {
                "processId": "p-api",
                "tick": 3000,
                "stepId": 40,
                "sourcePath": "src/gossip.py",
                "sourceLine": 19,
            },
            "targetJumps": [],
            "latencyUs": None,
            "isFuture": True,
        },
    ]


def _make_mock_session(
    extra_handler: Callable[[str, dict[str, Any]], dict[str, Any] | None] | None = None,
) -> tuple[Session, MockDaemonConnection]:
    all_edges = _sample_edges()

    def responder(cmd: str, args: dict[str, Any]) -> dict[str, Any]:
        if extra_handler is not None:
            override = extra_handler(cmd, args)
            if override is not None:
                return override

        if cmd == "ct/py-select-session-role":
            return {"success": True, "body": {"role": args["role"]}}

        if cmd == "ct/py-navigate":
            ticks = int(args.get("ticks", args.get("stepId", 0)))
            return {
                "success": True,
                "body": {
                    "path": f"{args.get('tracePath', '')}/main.py",
                    "line": 50,
                    "column": 1,
                    "ticks": ticks,
                },
            }

        if cmd == "ct/sequence-diagram-load":
            edges = list(all_edges)
            if args.get("topicFilter"):
                edges = [e for e in edges if e["topic"] in args["topicFilter"]]
            if args.get("deliveryStateFilter"):
                edges = [
                    e
                    for e in edges
                    if e["deliveryState"] in args["deliveryStateFilter"]
                ]
            if args.get("search"):
                q = str(args["search"]).lower()
                edges = [
                    e
                    for e in edges
                    if q in e["key"].lower() or q in e["label"].lower()
                ]
            start = int(args.get("startIndex", 0))
            count = int(args.get("count", 60))
            window = edges[start : start + count]
            return {
                "success": True,
                "body": {
                    "participants": _sample_participants(),
                    "topics": [
                        {"topic": "http", "count": 1},
                        {"topic": "gossipsub", "count": 2},
                    ],
                    "totalCount": len(edges),
                    "startIndex": start,
                    "hasMoreBefore": start > 0,
                    "hasMoreAfter": (start + len(window)) < len(edges),
                    "currentPlayheadIndex": 1,
                    "isLive": False,
                    "edges": window,
                },
            }

        if cmd == "ct/py-close-session":
            return {"success": True, "body": {}}

        return {"success": False, "message": f"Unhandled mock command: {cmd}"}

    conn = MockDaemonConnection(responder)
    body = {
        "sessionId": "testnet-run-1",
        "activeRole": "api",
        "processes": [
            {
                "role": "api",
                "processId": "p-api",
                "tracePath": "/traces/api",
                "language": "python",
                "totalEvents": 500,
                "isActive": True,
                "initialLocation": {"path": "src/api.py", "line": 10, "ticks": 100},
            },
            {
                "role": "worker-a",
                "processId": "p-worker-a",
                "tracePath": "/traces/worker-a",
                "language": "rust",
                "totalEvents": 800,
                "isActive": False,
            },
            {
                "role": "worker-b",
                "processId": "p-worker-b",
                "tracePath": "/traces/worker-b",
                "language": "nim",
                "totalEvents": 420,
                "isActive": False,
            },
        ],
    }
    sess = Session._from_open_response("/traces/session.toml", conn, body)  # type: ignore[arg-type]
    return sess, conn


# ---------------------------------------------------------------------------
# 1. open_session & Session lifecycle
# ---------------------------------------------------------------------------


def test_open_session_connects_and_wraps_roles(monkeypatch):
    def responder(cmd: str, args: dict[str, Any]) -> dict[str, Any]:
        if cmd == "ct/py-open-session":
            return {
                "success": True,
                "body": {
                    "sessionId": "demo-sess",
                    "activeRole": "frontend",
                    "processes": [
                        {
                            "role": "frontend",
                            "processId": "p0",
                            "tracePath": "/t/fe",
                            "language": "typescript",
                            "isActive": True,
                        },
                        {
                            "role": "backend",
                            "processId": "p1",
                            "tracePath": "/t/be",
                            "language": "rust",
                        },
                    ],
                },
            }
        if cmd == "ct/py-close-session":
            return {"success": True, "body": {}}
        return {"success": False, "message": "unexpected"}

    mock_conn = MockDaemonConnection(responder)
    monkeypatch.setattr(
        session_mod, "DaemonConnection", lambda **kwargs: mock_conn
    )

    with open_session("/nonexistent/session.toml") as s:
        assert mock_conn.connected
        assert s.roles == ["frontend", "backend"]
        assert s.active_role == "frontend"
        assert isinstance(s["backend"], Trace)
        assert s["p1"] is s["backend"]
        assert "frontend" in s
        assert "demo-sess" in str(s)
        with pytest.raises(KeyError, match="available roles"):
            _ = s["unknown-role"]

    assert mock_conn.closed
    assert any(cmd == "ct/py-close-session" for cmd, _ in mock_conn.sent)


def test_open_session_missing_raises_trace_not_found(monkeypatch):
    mock_conn = MockDaemonConnection(
        lambda cmd, args: {"success": False, "message": "session.toml not found"}
    )
    monkeypatch.setattr(
        session_mod, "DaemonConnection", lambda **kwargs: mock_conn
    )
    with pytest.raises(TraceNotFoundError, match="not found"):
        open_session("/missing/session.toml")
    assert mock_conn.closed


# ---------------------------------------------------------------------------
# 2. Strict lazy paging (Page[T]) & Correlations / Undelivered
# ---------------------------------------------------------------------------


def test_correlations_paging_and_jumps():
    sess, conn = _make_mock_session()

    page1 = sess.correlations(start=0, count=2)
    assert isinstance(page1, Page)
    assert len(page1) == 2
    assert page1.total == 3
    assert page1.has_more is True
    assert "+1 more; call .next_page()" in str(page1)

    # Fluent next_page() lazily fetches edge index 2
    page2 = page1.next_page()
    assert page2 is not None
    assert len(page2) == 1
    assert page2.start == 2
    assert page2.has_more is False
    assert page2.next_page() is None

    # 1:N multicast jump_to_sender and jump_to_receiver(role=...)
    multicast = page1[1]
    assert isinstance(multicast, Communication)
    assert multicast.kind == "multicast"
    assert multicast["topic"] == "gossipsub"

    loc_sender = multicast.jump_to_sender()
    assert sess.active_role == "api"
    assert loc_sender.line == 50
    assert sess["api"].ticks == 2000

    loc_worker_b = multicast.jump_to_receiver(role="worker-b")
    assert sess.active_role == "worker-b"
    assert sess["worker-b"].ticks == 2190
    assert loc_worker_b.path.startswith("/traces/worker-b")

    # Unknown receiver role gives an actionable error listing available receivers
    with pytest.raises(NavigationError, match="worker-a"):
        multicast.jump_to_receiver(role="nonexistent-peer")


def test_undelivered_filter_and_empty_receiver_hint():
    sess, conn = _make_mock_session()

    undel = sess.undelivered(boundary="gossipsub")
    assert len(undel) == 1
    edge = undel[0]
    assert edge.delivery_state == "undelivered"
    assert edge.key == "blk-913"
    assert "undelivered" in str(edge)

    # Verify wire arguments sent deliveryStateFilter=["undelivered"]
    cmd, args = conn.sent[-1]
    assert cmd == "ct/sequence-diagram-load"
    assert args["deliveryStateFilter"] == ["undelivered"]
    assert args["topicFilter"] == ["gossipsub"]

    # Jumping to receiver on an undelivered edge guides agent to jump_to_sender()
    with pytest.raises(NavigationError, match="jump_to_sender"):
        edge.jump_to_receiver()

    edge.jump_to_sender()
    assert sess.active_role == "api"
    assert sess["api"].ticks == 3000


@pytest.mark.parametrize("bad_count", [0, -1, MAX_PAGE_COUNT + 1, True])
def test_paging_enforces_hard_cap(bad_count):
    sess, _ = _make_mock_session()
    with pytest.raises(ValueError):
        sess.correlations(count=bad_count)


# ---------------------------------------------------------------------------
# 3. Windowed Sequence Diagram: to_mermaid() and token-budgeted to_table()
# ---------------------------------------------------------------------------


def test_sequence_diagram_to_mermaid_and_anchor_current():
    sess, conn = _make_mock_session()
    win = sess.sequence_diagram(
        start=0, count=60, topics=["http", "gossipsub"], anchor_current=True
    )
    assert isinstance(win, SequenceWindow)
    cmd, args = conn.sent[-1]
    assert cmd == "ct/sequence-diagram-load"
    assert args["anchorToCurrentStep"] is True
    assert args["activeProcessId"] == "p-api"
    assert args["activeTick"] == 100

    mermaid = win.to_mermaid()
    assert mermaid.startswith("sequenceDiagram")
    assert "participant api as api (python)" in mermaid
    assert "participant worker_a as worker-a (rust)" in mermaid
    assert "api->>worker_a: [http] POST /orders (450us)" in mermaid
    assert "api->>worker_b: [gossipsub] block#912 (810us)" in mermaid
    assert "api--xexternal: [gossipsub] block#913 - dropped (undelivered)" in mermaid
    assert "Note over api: playhead @ edge #1" in mermaid

    # include_future=False hides future edges
    mermaid_past = win.to_mermaid(include_future=False)
    assert "block#913" not in mermaid_past


@pytest.mark.parametrize("budget", [120, 200, 400, 800])
def test_sequence_window_to_table_strict_budget_invariant(budget):
    # Generate 50 edges to force trimming at small budgets
    many_edges = [
        {
            "index": i,
            "kind": "matched",
            "deliveryState": "delivered",
            "topic": "gossipsub",
            "label": f"block-payload-{i:04d}-extra-detail",
            "key": f"blk-{i:04d}",
            "fromParticipant": 0,
            "toParticipants": [1],
            "sourceJump": {"processId": "p-api", "tick": 1000 + i, "stepId": i},
            "targetJumps": [
                {"processId": "p-worker-a", "tick": 1050 + i, "stepId": i + 100}
            ],
            "latencyUs": 120 + i,
            "isFuture": False,
        }
        for i in range(50)
    ]

    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/sequence-diagram-load":
            return {
                "success": True,
                "body": {
                    "participants": _sample_participants(),
                    "topics": [{"topic": "gossipsub", "count": 50}],
                    "totalCount": 120,
                    "startIndex": 0,
                    "hasMoreBefore": False,
                    "hasMoreAfter": True,
                    "edges": many_edges,
                },
            }
        return None

    sess, _ = _make_mock_session(extra_handler=override)
    win = sess.sequence_diagram(count=50)
    table = win.to_table(budget_tokens=budget)
    est_tokens = math.ceil(len(table) / 4)
    assert est_tokens <= budget, f"exceeded budget {budget}: got {est_tokens}"
    if budget <= 400:
        assert "trimmed by budget_tokens=" in table


@pytest.mark.parametrize("bad_budget", [50, 0, -10, 20000, True])
def test_sequence_window_to_table_refuses_bad_budget(bad_budget):
    sess, _ = _make_mock_session()
    win = sess.sequence_diagram()
    with pytest.raises(ValueError, match="budget_tokens"):
        win.to_table(budget_tokens=bad_budget)


# ---------------------------------------------------------------------------
# 4. Patch-anchored markers & tracepoints + AnchorDriftError
# ---------------------------------------------------------------------------


def test_apply_marker_patch_non_strict_and_strict_drift():
    diff_text = """\
--- a/src/api.py
+++ b/src/api.py
@@ -18,3 +18,4 @@ def send_order(order):
   validate(order)
+  # codetracer: send "orders" key=order.id show=order.total
   transport.send(order)
"""

    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/py-apply-marker-patch":
            return {
                "success": True,
                "body": {
                    "appliedCount": 1,
                    "shiftedCount": 1,
                    "fuzzyCount": 0,
                    "driftedCount": 1,
                    "markersRegistered": 1,
                    "tracepointsRegistered": 1,
                    "diagnostics": [
                        {
                            "path": "src/api.py",
                            "status": "shifted",
                            "originalLine": 19,
                            "resolvedLine": 24,
                            "delta": 5,
                        },
                        {
                            "path": "src/worker.py",
                            "status": "ambiguous",
                            "candidates": [42, 87],
                            "reason": "2 identical context windows matched",
                        },
                    ],
                },
            }
        return None

    sess, _ = _make_mock_session(extra_handler=override)

    res = sess.apply_marker_patch(diff_text, strict=False)
    assert isinstance(res, PatchApplyResult)
    assert res.applied_count == 1
    assert res.shifted_count == 1
    assert res.drifted_count == 1
    assert res.ok is False
    assert "shifted +5" in str(res)
    assert "candidates=[42, 87]" in str(res)

    with pytest.raises(AnchorDriftError) as exc_info:
        sess.apply_marker_patch(diff_text, strict=True)
    err = exc_info.value
    assert err.path == "src/worker.py"
    assert err.status == "ambiguous"
    assert err.candidates == [42, 87]
    assert "42" in err.hint and "87" in err.hint
    assert len(err.diagnostics) == 2


def test_add_correlation_marker_and_context_anchored_tracepoint():
    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/py-add-correlation-marker":
            if args.get("anchorContext", {}).get("anchor") == "missing()":
                return {
                    "success": False,
                    "message": "anchor unmatched",
                    "body": {
                        "anchorStatus": "unmatched",
                        "path": args["path"],
                        "reason": "statement deleted",
                    },
                }
            return {
                "success": True,
                "body": {
                    "path": args["path"],
                    "status": "exact",
                    "resolvedLine": 42,
                    "markerId": "m-1",
                },
            }
        if cmd == "ct/py-add-tracepoint":
            if args.get("anchorContext", {}).get("anchor") == "dup_call()":
                return {
                    "success": False,
                    "message": "anchor ambiguous",
                    "body": {
                        "anchorStatus": "ambiguous",
                        "path": args["path"],
                        "candidates": [12, 34],
                    },
                }
            return {"success": True, "body": {"tracepointId": 7}}
        return None

    sess, conn = _make_mock_session(extra_handler=override)

    diag = sess.add_correlation_marker(
        "src/api.py",
        "send",
        "orders",
        "order.id",
        show="order.total",
        anchor="transport.send(order)",
        before=["validate(order)"],
    )
    assert isinstance(diag, AnchorDiagnostic)
    assert diag.ok and diag.resolved_line == 42

    with pytest.raises(AnchorDriftError) as drift:
        sess.add_correlation_marker(
            "src/api.py", "send", "orders", "order.id", anchor="missing()"
        )
    assert drift.value.status == "unmatched"
    assert "read_source" in drift.value.hint

    api = sess["api"]
    # Legacy positional tracepoint form still works identically!
    tp_legacy = api.add_tracepoint("src/api.py", 42, "log(order.id)")
    assert tp_legacy == 7
    assert conn.sent[-1] == (
        "ct/py-add-tracepoint",
        {
            "tracePath": "/traces/api",
            "path": "src/api.py",
            "expression": "log(order.id)",
            "line": 42,
        },
    )

    # New context-anchored form sends anchorContext
    tp_ctx = api.add_tracepoint(
        "src/api.py",
        "log(order.id, status)",
        anchor="return send_response(order)",
        before=["status = 200"],
        function="handle_order",
        line=55,
    )
    assert tp_ctx == 7
    _, sent_args = conn.sent[-1]
    assert sent_args["anchorContext"] == {
        "anchor": "return send_response(order)",
        "before": ["status = 200"],
        "functionHint": "handle_order",
        "lineHint": 55,
    }

    # Ambiguous tracepoint anchor raises AnchorDriftError with candidate lines
    with pytest.raises(AnchorDriftError) as tp_drift:
        api.add_tracepoint("src/api.py", "log(x)", anchor="dup_call()")
    assert tp_drift.value.candidates == [12, 34]
    assert "12" in tp_drift.value.hint


# ---------------------------------------------------------------------------
# 5. Unified Chronology & Value History & RefusalError
# ---------------------------------------------------------------------------


def test_chronology_presets_pagination_and_fluent_goto():
    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/event-load":
            return {
                "success": True,
                "body": {
                    "totalCount": 3,
                    "events": [
                        {
                            "eventIndex": 0,
                            "kind": "trace_log",
                            "importance": "high_level",
                            "category": "http",
                            "schemaId": "http",
                            "processName": "api",
                            "content": "POST /orders -> 500",
                            "directLocationRRTicks": 1450,
                            "durationNs": 12_500_000,
                            "status": "500",
                            "highLevelPath": "src/api.py",
                            "highLevelLine": 77,
                            "fields": {"method": "POST", "path": "/orders"},
                        }
                    ],
                },
            }
        return None

    sess, conn = _make_mock_session(extra_handler=override)
    api = sess["api"]

    reqs = api.chronology(preset="http", count=1)
    assert isinstance(reqs, Page)
    assert reqs.total == 3
    assert reqs.has_more is True
    ev = reqs[0]
    assert isinstance(ev, ChronologyEvent)
    assert ev.category == "http"
    assert ev.status == "500"
    assert "POST /orders" in str(ev)

    cmd, args = conn.sent[-1]
    assert cmd == "ct/event-load"
    assert args["importance"] == "high_level"
    assert args["categories"] == ["http"]
    assert args["schemaId"] == "http"

    ev.goto()
    assert api.ticks == 1450

    with pytest.raises(ValueError, match="Unknown chronology preset"):
        api.chronology(preset="invalid_preset")


def test_value_history_and_backend_refusal():
    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/load-history":
            if args["variableName"] == "native_only_var":
                return {
                    "success": False,
                    "message": "6206: backendLacksValueHistory",
                    "body": {
                        "refusal": "backendLacksValueHistory",
                        "refusalCode": "6206",
                    },
                }
            return {
                "success": True,
                "body": {
                    "total": 2,
                    "history": [
                        {
                            "index": 0,
                            "value": {"kind": 7, "i": "100"},
                            "ticks": 500,
                            "stepId": 5,
                            "location": {"path": "src/api.py", "line": 20},
                            "originSummary": "literal 100",
                        },
                        {
                            "index": 1,
                            "value": {"kind": 7, "i": "-50"},
                            "ticks": 900,
                            "stepId": 9,
                            "location": {"path": "src/api.py", "line": 31},
                            "originSummary": "total - discount",
                        },
                    ],
                },
            }
        return None

    sess, conn = _make_mock_session(extra_handler=override)
    api = sess["api"]

    hist = api.value_history("order_total", start=0, count=10)
    assert isinstance(hist, Page)
    assert len(hist) == 2
    assert isinstance(hist[1], ValueChange)
    assert hist[1].previous_value == "100"
    assert hist[1].value == "-50"
    assert "100 -> -50" in str(hist[1])
    hist[1].goto()
    assert api.ticks == 900

    # Refusal raises RefusalError (which is also a TraceError) with code + hint
    with pytest.raises(RefusalError) as exc_info:
        api.value_history("native_only_var")
    err = exc_info.value
    assert isinstance(err, TraceError)
    assert err.code == "6206"
    assert err.refusal == "backendLacksValueHistory"
    assert "add_tracepoint" in err.hint


# ---------------------------------------------------------------------------
# 6. Cross-process origin() + CorrelationTransition + fluent hop.goto()
# ---------------------------------------------------------------------------


def test_cross_process_origin_and_hop_goto():
    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/py-origin-chain":
            assert args["crossProcess"] is True
            assert args["maxHops"] == 20
            assert args["sessionPath"] == "/traces/session.toml"
            return {
                "success": True,
                "body": {
                    "queryVariable": "payload",
                    "queryStepId": 30,
                    "hops": [
                        {
                            "kind": "trivialCopy",
                            "targetExpr": "payload",
                            "sourceExpr": "envelope.body",
                            "sourceVariable": "envelope",
                            "location": {"path": "src/worker.rs", "line": 112},
                            "sourceText": "let payload = envelope.body;",
                            "stepId": 30,
                            "ticks": 2150,
                            "recordingId": "worker-a",
                            "correlationTransition": {
                                "direction": "recv",
                                "boundaryId": "gossipsub",
                                "matchKeyText": "envelope.id",
                                "matchKeyValue": "blk-912",
                                "matchedRecordingId": "api",
                                "matchedStepId": 25,
                            },
                            "operandSnapshots": [],
                            "truncatedOperands": False,
                            "confidence": 0.95,
                        },
                        {
                            "kind": "literal",
                            "targetExpr": "msg",
                            "sourceExpr": "\"corrupt\"",
                            "sourceVariable": None,
                            "location": {"path": "src/gossip.py", "line": 15},
                            "sourceText": "msg = 'corrupt'",
                            "stepId": 25,
                            "ticks": 2000,
                            "recordingId": "api",
                            "operandSnapshots": [],
                            "truncatedOperands": False,
                            "confidence": 0.98,
                        },
                    ],
                    "terminator": {"kind": "literal", "expression": "'corrupt'"},
                    "truncated": False,
                    "confidence": 0.95,
                },
            }
        return None

    sess, _ = _make_mock_session(extra_handler=override)
    worker = sess["worker-a"]

    chain = worker.origin("payload", cross_process=True, max_hops=20)
    assert isinstance(chain, OriginChain)
    assert len(chain) == 2
    corr = chain[0].correlation_transition
    assert isinstance(corr, CorrelationTransition)
    assert corr.boundary_id == "gossipsub"
    assert corr.matched_recording_id == "api"
    assert "<~> [gossipsub]" in str(chain)

    # Fluent hop.goto() on hop[1] switches session to "api" and seeks to tick 2000
    chain[1].goto()
    assert sess.active_role == "api"
    assert sess["api"].ticks == 2000


# ---------------------------------------------------------------------------
# 7. Macro expansions, generated code, branch coverage & UI handoff
# ---------------------------------------------------------------------------


def test_macro_generated_code_coverage_and_present_in_ui():
    def override(cmd: str, args: dict[str, Any]) -> dict[str, Any] | None:
        if cmd == "ct/py-macro-expansions":
            return {
                "success": True,
                "body": {
                    "expansions": [
                        {
                            "name": "assert_valid!",
                            "callSite": {"path": "src/lib.rs", "line": 12},
                            "expandedCode": "if !ok { panic!(\"invalid\"); }",
                            "depth": 0,
                            "ticks": 3100,
                        }
                    ]
                },
            }
        if cmd == "ct/py-generated-code":
            return {
                "success": True,
                "body": {
                    "sourceLocation": {"path": "src/app.ts", "line": 18},
                    "generatedPath": "dist/app.js",
                    "generatedLine": 94,
                    "generatedText": "return computeTotal(items);",
                    "language": "javascript",
                    "mappings": [{"srcCol": 4, "genCol": 2}],
                    "ticks": 3200,
                },
            }
        if cmd == "ct/py-branch-coverage":
            return {
                "success": True,
                "body": {
                    "path": "src/api.py",
                    "function": "handle_order",
                    "totalBranches": 4,
                    "coveredBranches": 3,
                    "missedLines": [61],
                    "branches": [
                        {
                            "line": 58,
                            "branchId": "b0",
                            "takenCount": 5,
                            "notTakenCount": 1,
                            "condition": "order.valid",
                        },
                        {
                            "line": 61,
                            "branchId": "b1",
                            "takenCount": 0,
                            "notTakenCount": 5,
                            "condition": "order.total < 0",
                        },
                    ],
                },
            }
        if cmd == "ct/py-present-in-ui":
            return {
                "success": True,
                "body": {
                    "roomUrl": args.get("roomUrl") or "https://ct.local/room/r-99",
                    "sessionId": args["sessionId"],
                    "role": args["role"],
                    "ticks": args["ticks"],
                    "location": args["location"],
                    "note": args.get("note", ""),
                    "connectedClients": 2,
                    "deepLink": "https://ct.local/room/r-99?role=worker-a&ticks=2150",
                },
            }
        return None

    sess, conn = _make_mock_session(extra_handler=override)
    api = sess["api"]

    macros = api.macro_expansions("src/lib.rs", 12)
    assert len(macros) == 1
    assert isinstance(macros[0], MacroExpansion)
    assert "assert_valid!" in str(macros[0])
    macros[0].goto()
    assert api.ticks == 3100

    gen = api.generated_code("src/app.ts", 18)
    assert isinstance(gen, GeneratedCodeView)
    assert gen.generated_path == "dist/app.js"
    assert "dist/app.js:94" in str(gen)
    gen.goto()
    assert api.ticks == 3200

    cov = api.branch_coverage("src/api.py", func="handle_order")
    assert isinstance(cov, BranchCoverage)
    assert cov.coverage_pct == 75.0
    assert cov.missed_lines == [61]
    assert "75.0%" in str(cov)

    receipt = sess.present_in_ui(
        room_url="https://ct.local/room/r-99",
        note="Worker dropped block #913 here",
        role="worker-a",
        ticks=2150,
        open_panels=["sequence_diagram", "event_log"],
    )
    assert isinstance(receipt, HandoffReceipt)
    assert receipt.connected_clients == 2
    assert receipt.role == "worker-a"
    assert "Worker dropped block #913 here" in str(receipt)
    cmd, sent_args = conn.sent[-1]
    assert cmd == "ct/py-present-in-ui"
    assert sent_args["openPanels"] == ["sequence_diagram", "event_log"]


# ---------------------------------------------------------------------------
# 8. Stub-vs-Runtime Symbol & Signature Parity (CI gate)
# ---------------------------------------------------------------------------


def _extract_stub_exports(pyi_path: Path) -> set[str]:
    tree = ast.parse(pyi_path.read_text(encoding="utf-8"))
    names: set[str] = set()
    for node in tree.body:
        if isinstance(node, ast.ImportFrom):
            for alias in node.names:
                names.add(alias.asname or alias.name)
        elif isinstance(node, (ast.ClassDef, ast.FunctionDef)):
            names.add(node.name)
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            names.add(node.target.id)
    return names


def _extract_stub_class_methods(pyi_path: Path, class_name: str) -> dict[str, list[set[str]]]:
    tree = ast.parse(pyi_path.read_text(encoding="utf-8"))
    methods: dict[str, list[set[str]]] = {}
    for node in tree.body:
        if isinstance(node, ast.ClassDef) and node.name == class_name:
            for item in node.body:
                if isinstance(item, ast.FunctionDef) and not item.name.startswith("_"):
                    param_names = {
                        a.arg
                        for a in (
                            item.args.posonlyargs
                            + item.args.args
                            + item.args.kwonlyargs
                        )
                        if a.arg != "self"
                    }
                    methods.setdefault(item.name, []).append(param_names)
    return methods


def test_init_stub_and_runtime_export_parity():
    pkg_dir = Path(codetracer.__file__).parent
    stub_exports = _extract_stub_exports(pkg_dir / "__init__.pyi")
    runtime_all = set(codetracer.__all__)

    missing_in_stub = runtime_all - stub_exports
    extra_in_stub = (stub_exports - runtime_all) - {"__version__", "__all__"}
    assert not missing_in_stub, f"Missing in __init__.pyi: {missing_in_stub}"
    assert not extra_in_stub, f"Extra in __init__.pyi not in __all__: {extra_in_stub}"
    for sym in runtime_all:
        assert hasattr(codetracer, sym), f"{sym} listed in __all__ but missing at runtime"


@pytest.mark.parametrize(
    "module_file,cls",
    [
        ("session.pyi", Session),
        ("session.pyi", Page),
        ("session.pyi", Communication),
        ("session.pyi", SequenceWindow),
        ("trace.pyi", Trace),
    ],
)
def test_class_method_stub_vs_runtime_parity(module_file: str, cls: type):
    pkg_dir = Path(codetracer.__file__).parent
    stub_methods = _extract_stub_class_methods(pkg_dir / module_file, cls.__name__)
    assert stub_methods, f"No public methods parsed for {cls.__name__} in {module_file}"

    for method_name, overload_param_sets in stub_methods.items():
        assert hasattr(cls, method_name), (
            f"{cls.__name__}.{method_name} present in {module_file} but missing at runtime"
        )
        attr = getattr(cls, method_name)
        if isinstance(attr, property):
            continue
        sig = inspect.signature(attr)
        runtime_params = {p for p in sig.parameters if p != "self"}
        if len(overload_param_sets) == 1:
            assert overload_param_sets[0] == runtime_params, (
                f"Parameter mismatch on {cls.__name__}.{method_name}: "
                f"stub={overload_param_sets[0]} vs runtime={runtime_params}"
            )
        else:
            # Overloaded methods (e.g. add_tracepoint): every keyword/named
            # param across overloads must be accepted by runtime.
            union_kw = set().union(*overload_param_sets)
            # Legacy overload uses `line` + `expression`, new uses `expr` + `anchor`...
            for p in union_kw - {"expr", "line"}:
                assert p in runtime_params, (
                    f"Overload param {p!r} missing from runtime {cls.__name__}.{method_name}"
                )
