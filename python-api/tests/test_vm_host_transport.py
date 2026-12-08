"""Tests for VmHostConnection & transport="vm_host" (Headless ViewModel RPC host).

Verifies the canonical architectural invariant:
  Python API calls flow purely through ``headless_vm_rpc`` -> shared headless
  ViewModels (``DebuggerSession`` -> ``SessionViewModel`` ->
  ``SequenceDiagramVM`` / ``EventLogVM`` / ``CalltraceVM`` / ``StateVM`` /
  ``FlowVM`` / ``OriginChainVM``), with zero bypassed ViewModel logic.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest

from codetracer import (
    TraceError,
    VmHostConnection,
    open_session,
)


def _make_in_process_vm_handler():
    """Minimal JSON-RPC 2.0 mock of headless_vm_rpc.nim for deterministic unit tests."""
    seen: list[tuple[str, dict[str, Any]]] = []
    state: dict[str, Any] = {
        "active_process_id": "rec-api",
        "sync_scroll": True,
    }

    def handler(req: dict[str, Any]) -> dict[str, Any]:
        assert req["jsonrpc"] == "2.0"
        method = req["method"]
        params = req.get("params") or {}
        seen.append((method, params))

        if method == "vm/open-session":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "sessionPath": params.get("sessionPath", ""),
                    "phase": "dspReady",
                    "activeProcessId": "rec-api",
                    "syncScrollEnabled": True,
                    "processes": [
                        {
                            "recordingId": "rec-api",
                            "processId": "rec-api",
                            "role": "api",
                            "displayName": "API",
                            "language": "Python",
                            "isActive": True,
                        },
                        {
                            "recordingId": "rec-worker",
                            "processId": "rec-worker",
                            "role": "worker",
                            "displayName": "Worker",
                            "language": "Rust",
                            "isActive": False,
                        },
                    ],
                },
            }

        if method == "vm/select-process":
            wanted = params.get("processId") or params.get("role") or "rec-api"
            state["active_process_id"] = (
                "rec-worker" if wanted in ("worker", "rec-worker") else "rec-api"
            )
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "activeProcessId": state["active_process_id"],
                    "calltraceActiveProcessId": state["active_process_id"],
                    "sequenceActiveProcessId": state["active_process_id"],
                },
            }

        if method == "vm/sequence-diagram":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "participants": [
                        {
                            "index": 0,
                            "processId": "rec-api",
                            "label": "API",
                            "language": "Python",
                            "role": "api",
                            "edgeCount": 2,
                        },
                        {
                            "index": 1,
                            "processId": "rec-worker",
                            "label": "Worker",
                            "language": "Rust",
                            "role": "worker",
                            "edgeCount": 2,
                        },
                    ],
                    "topics": [{"topic": "jobs", "count": 2}],
                    "headerCounters": [
                        {
                            "id": "undelivered",
                            "label": "Undelivered",
                            "count": 1,
                            "severity": "error",
                            "showStepper": True,
                            "nextIndex": 1,
                            "prevIndex": 1,
                        }
                    ],
                    "startIndex": int(params.get("startIndex", 0)),
                    "totalCount": 2,
                    "hasMoreBefore": False,
                    "hasMoreAfter": False,
                    "currentPlayheadIndex": 0,
                    "isLive": False,
                    "edges": [
                        {
                            "index": 0,
                            "kind": "matched",
                            "deliveryState": "delivered",
                            "topic": "jobs",
                            "label": "job#1",
                            "key": "1",
                            "fromParticipant": 0,
                            "toParticipants": [1],
                            "sourceJump": {"processId": "rec-api", "tick": 100, "stepId": 100},
                            "targetJumps": [{"processId": "rec-worker", "tick": 140, "stepId": 140}],
                            "latencyUs": 40000,
                            "isFuture": False,
                        },
                        {
                            "index": 1,
                            "kind": "unmatched",
                            "deliveryState": "undelivered",
                            "topic": "jobs",
                            "label": "job#2",
                            "key": "2",
                            "fromParticipant": 0,
                            "toParticipants": [],
                            "sourceJump": {"processId": "rec-api", "tick": 250, "stepId": 250},
                            "targetJumps": [],
                            "isFuture": False,
                        },
                    ],
                },
            }

        if method == "vm/sequence-jump-match":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "counterId": params.get("counterId", ""),
                    "direction": params.get("direction", "next"),
                    "selectedEdgeIndex": 1,
                    "matchedEdge": {"index": 1, "label": "job#2"},
                    "eventLogSyncScroll": {"serial": 1, "targetRow": 1, "targetTick": 250},
                },
            }

        if method == "vm/toggle-sync-scroll":
            if "enabled" in params:
                state["sync_scroll"] = bool(params["enabled"])
            else:
                state["sync_scroll"] = not state["sync_scroll"]
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "syncScrollEnabled": state["sync_scroll"],
                    "sequenceDiagramSyncEnabled": state["sync_scroll"],
                    "eventLogSyncEnabled": state["sync_scroll"],
                },
            }

        if method in ("vm/search-event-log", "vm/chronology"):
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "searchQuery": params.get("query", params.get("search", "")),
                    "start": 0,
                    "count": 20,
                    "total": 1,
                    "hasMore": False,
                    "items": [
                        {
                            "id": 11,
                            "kind": "TraceLog",
                            "category": "TraceLog",
                            "path": "api.py",
                            "line": 28,
                            "message": "dropped job#2",
                            "ticks": 250,
                            "stepId": 250,
                        }
                    ],
                },
            }

        if method == "vm/calltrace":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "activeProcessId": state["active_process_id"],
                    "items": [
                        {
                            "index": 0,
                            "depth": 0,
                            "callee": "enqueue_job",
                            "path": "api.py",
                            "line": 12,
                            "ticks": 100,
                        }
                    ],
                    "total": 1,
                    "hasMore": False,
                },
            }

        if method == "vm/navigate":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {
                    "sessionId": "vm-session-1",
                    "action": params.get("action", "goto_ticks"),
                    "rrTicks": int(params.get("ticks", 250)),
                    "location": {"path": "api.py", "line": 28, "column": 0},
                },
            }

        if method == "vm/close-session":
            return {
                "jsonrpc": "2.0",
                "id": req["id"],
                "result": {"sessionId": "vm-session-1", "closed": True},
            }

        return {
            "jsonrpc": "2.0",
            "id": req["id"],
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    return handler, seen


def test_vm_host_connection_enforces_vm_only_methods():
    handler, seen = _make_in_process_vm_handler()
    conn = VmHostConnection(handler=handler)
    conn.connect()
    assert conn.is_vm_host is True

    with pytest.raises(ValueError, match="only permits 'vm/\\*'"):
        conn.call("ct/sequence-diagram-load", {})

    with pytest.raises(TraceError, match="forbids bypassing ViewModels"):
        conn.send_request("ct/unmapped-raw-dap-command", {})

    assert seen == []
    conn.close()


def test_open_session_vm_host_transport_in_process_zero_bypass():
    handler, seen = _make_in_process_vm_handler()
    with open_session(
        "/tmp/fake-session/session.toml",
        transport="vm_host",
        vm_host_handler=handler,
    ) as s:
        assert isinstance(s._connection, VmHostConnection)
        assert s.roles == ["api", "worker"]
        assert s.active_role == "api"

        s.select("worker")
        assert s.active_role == "worker"

        win = s.sequence_diagram(count=20)
        assert win.total == 2
        assert len(win.edges) == 2
        assert "sequenceDiagram" in win.to_mermaid()
        assert len(win.to_table(budget_tokens=600)) <= 600 * 4

        jump = s.sequence_jump_match("undelivered", direction="next")
        assert jump["selectedEdgeIndex"] == 1
        assert jump["eventLogSyncScroll"]["targetTick"] == 250

        assert s.toggle_sync_scroll(enabled=False) is False
        assert s.toggle_sync_scroll(enabled=True) is True

        ev_page = s.search_event_log("dropped", count=20)
        assert len(ev_page) == 1
        assert "dropped job#2" in ev_page[0].message

        chron_page = s.active.chronology(preset="high_level", count=20)
        assert len(chron_page) == 1

    methods = [m for m, _ in seen]
    assert methods == [
        "vm/open-session",
        "vm/select-process",
        "vm/sequence-diagram",
        "vm/sequence-jump-match",
        "vm/toggle-sync-scroll",
        "vm/toggle-sync-scroll",
        "vm/search-event-log",
        "vm/chronology",
        "vm/close-session",
    ]
    assert all(m.startswith("vm/") for m in methods)


def test_open_session_rejects_unknown_transport():
    with pytest.raises(ValueError, match="Unsupported transport"):
        open_session("/tmp/fake", transport="raw_dap_bypass")


def test_end_to_end_python_to_compiled_nim_headless_vm_rpc_cli():
    """Live subprocess integration test: Python -> VmHostConnection -> compiled Nim headless_vm_rpc_cli -> shared headless ViewModels."""
    repo_root = Path(__file__).resolve().parents[2]
    cli_bin = repo_root / "build" / "headless_vm_rpc_cli"
    if not cli_bin.exists():
        pytest.skip(f"Compiled Nim headless_vm_rpc_cli not found at {cli_bin}")

    demo_processes = [
        {"recordingId": "rec-cl-nimbus", "role": "cl_0_nimbus", "displayName": "Nimbus", "threadCount": 2},
        {"recordingId": "rec-cl-prysm", "role": "cl_1_prysm", "displayName": "Prysm", "threadCount": 2},
        {"recordingId": "rec-el-geth", "role": "el_0_geth", "displayName": "Geth", "threadCount": 3},
    ]

    with open_session(
        "/tmp/eth-demo/session.toml",
        transport="vm_host",
        vm_host_command=[str(cli_bin), "--mock-demo"],
        processes=demo_processes,
    ) as s:
        conn = s._connection
        assert isinstance(conn, VmHostConnection)
        assert s.roles == ["cl_0_nimbus", "cl_1_prysm", "el_0_geth"]
        assert s.active_role == "cl_0_nimbus"

        # 1. Switch process via CalltraceVM + SessionViewModel
        s.select("el_0_geth")
        assert s.active_role == "el_0_geth"

        # 2. Load sequence diagram via SequenceDiagramVM
        win = s.sequence_diagram(count=20)
        assert win.total == 4
        assert len(win.participants) == 3
        assert len(win.edges) == 4
        mermaid = win.to_mermaid()
        assert "sequenceDiagram" in mermaid
        assert "Nimbus" in mermaid

        # 3. Quick-jump anomaly counter via SequenceDiagramVM.stepCounter + EventLogVM synced scroll
        jump = s.sequence_jump_match("undelivered", direction="next")
        assert jump["selectedEdgeIndex"] == 3
        assert jump["matchedEdge"]["topic"] == "attestation-gossip"

        # 4. Toggle synced scrolling via SessionViewModel
        assert s.toggle_sync_scroll(enabled=False) is False
        assert s.toggle_sync_scroll(enabled=True) is True

        # 5. Live search Event Log via EventLogVM
        ev_page = s.search_event_log("slow", count=10)
        assert len(ev_page) == 1
        assert "engine_newPayload slow" in ev_page[0].message

        # 6. Query CalltraceVM via vm/calltrace
        ct_res = conn.call("vm/calltrace", {"reload": True})
        assert ct_res["activeProcessId"] == "rec-el-geth"
        assert len(ct_res["processes"]) == 3

        # Audit trail: EVERY call went exclusively through vm/* headless ViewModels!
        methods = [m for m, _ in conn.rpc_log]
        assert len(methods) >= 7
        assert all(m.startswith("vm/") for m in methods)
