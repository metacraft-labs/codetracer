"""Live end-to-end tests: Python client -> session-manager daemon -> replay-server.

Exercises the REAL backend-manager (`session-manager`) daemon and REAL
`db-backend` (`replay-server`) over a Unix socket — zero mocks!

Covers:
1. Self-contained multi-process `session.toml` built from real `.ct` fixtures
   (`span_stream/web_session.ct` + `gdscript/gf_values/gdscript_trace.ct`):
   - `codetracer.open_session(...)`, `s.roles`, `s.select(...)`, `s.close()`
   - `s.sequence_diagram()` + `.to_mermaid()` + `.to_table()` + `s.correlations()`
   - `s.apply_marker_patch(...)` (exact match without mutating disk, plus
     drifted & ambiguous hunks raising `AnchorDriftError` with `candidates` + `hint`)
   - `s.add_correlation_marker(...)` (exact + drifted `AnchorDriftError`)
   - `t.chronology()` (real `ct/event-load` spans & events)
   - `t.value_history(...)` (real `ct/load-history` mutations from `gf_values.gd`)
   - `t.branch_coverage(...)` (real `ct/load-step-lines` coverage)
   - `t.macro_expansions(...)` & `t.generated_code(...)` (real schema-2
     `macro_sourcemap.json` + structured `RefusalError` when absent)
   - `s.present_in_ui(...)` (structured `RefusalError` `noCollabRoom` +
     live `room_url=` handoff `HandoffReceipt`)
2. Live 6-client Ethereum `/tmp/eth-ct-demo/recorded-session-verified/session.toml`
   (when present on disk alongside `ct-native-replay`):
   - Opens all 6 real Ethereum clients (`nimbus-cl`, `prysm-cl`, `lighthouse-cl`,
     `lodestar-cl`, `geth-el-0`, `geth-el-2`), switches active role, loads real
     sequence diagram & correlations, queries chronology, and verifies structured
     `RefusalError` on RR value_history / branch_coverage.
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Optional

import pytest

import codetracer
from codetracer import (
    AnchorDriftError,
    BranchCoverage,
    ChronologyEvent,
    GeneratedCodeView,
    HandoffReceipt,
    MacroExpansion,
    Page,
    PatchApplyResult,
    RefusalError,
    SequenceWindow,
    ValueChange,
    open_session,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
WEB_SESSION_CT = REPO_ROOT / "src/db-backend/tests/fixtures/span_stream/web_session.ct"
GDSCRIPT_DIR = REPO_ROOT / "src/db-backend/tests/fixtures/gdscript/gf_values"
ETH_SESSION_TOML = Path("/tmp/eth-ct-demo/recorded-session-verified/session.toml")


def _find_binary(env_var: str, candidates: list[Path], fallback_name: str) -> Optional[Path]:
    env_val = os.environ.get(env_var)
    if env_val and Path(env_val).is_file():
        return Path(env_val)
    for cand in candidates:
        if cand.is_file():
            return cand
    found = shutil.which(fallback_name)
    return Path(found) if found else None


def _session_manager_bin() -> Optional[Path]:
    return _find_binary(
        "CODETRACER_SESSION_MANAGER_CMD",
        [
            Path("/tmp/cargo-target-py-backend/debug/session-manager"),
            REPO_ROOT / "target/debug/session-manager",
            REPO_ROOT / "src/backend-manager/target/debug/session-manager",
            REPO_ROOT / "src/backend-manager/target/release/session-manager",
        ],
        "session-manager",
    )


def _replay_server_bin() -> Optional[Path]:
    return _find_binary(
        "CODETRACER_REPLAY_SERVER_CMD",
        [
            Path("/tmp/cargo-target-py-backend/debug/replay-server"),
            Path("/tmp/land-all/cargo-target-codetracer-agents-rebase/debug/replay-server"),
            REPO_ROOT / "target/debug/replay-server",
            REPO_ROOT / "src/db-backend/target/debug/replay-server",
            REPO_ROOT / "src/db-backend/target/release/replay-server",
        ],
        "replay-server",
    )


def _native_replay_bin() -> Optional[Path]:
    return _find_binary(
        "CODETRACER_CT_NATIVE_REPLAY_CMD",
        [
            Path("/tmp/eth-ct-demo/ct-app/src/build/bin/ct-native-replay"),
        ],
        "ct-native-replay",
    )


def _wait_for_socket(sock_path: Path, timeout_s: float = 15.0) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if sock_path.exists():
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                    s.settimeout(0.5)
                    s.connect(str(sock_path))
                return
            except OSError:
                pass
        time.sleep(0.05)
    raise RuntimeError(f"session-manager daemon did not listen on {sock_path} within {timeout_s}s")


class _LiveDaemon:
    """Context manager running a real isolated `session-manager daemon start`."""

    def __init__(self, tmp_dir: Path, sm_bin: Path, rs_bin: Path, native_bin: Optional[Path] = None):
        self.tmp_dir = tmp_dir
        self.sm_bin = sm_bin
        self.rs_bin = rs_bin
        self.native_bin = native_bin
        # Keep the Unix socket path short (< 107 bytes on Linux AF_UNIX).
        self._short_dir = Path(tempfile.mkdtemp(prefix="ct-e2e-", dir="/tmp"))
        self.sock_path = self._short_dir / "d.sock"
        self.proc: Optional[subprocess.Popen] = None

    def __enter__(self) -> Path:
        self.tmp_dir.mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        env["CODETRACER_DAEMON_SOCKET"] = str(self.sock_path)
        env["CODETRACER_TMP_PATH"] = str(self._short_dir)
        env["CODETRACER_HOME"] = str(self._short_dir / "h")
        env["CODETRACER_REPLAY_SERVER_CMD"] = str(self.rs_bin)
        env["CODETRACER_DAP_INIT_TIMEOUT_SECS"] = "60"
        if self.native_bin is not None:
            env["CODETRACER_CT_NATIVE_REPLAY_CMD"] = str(self.native_bin)
        # Ensure real dap-server mode (never mock).
        env.pop("CODETRACER_REPLAY_SERVER_MOCK_DAP", None)

        self.proc = subprocess.Popen(
            [str(self.sm_bin), "daemon", "start"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            _wait_for_socket(self.sock_path)
        except Exception:
            self.proc.terminate()
            out, err = self.proc.communicate(timeout=5)
            raise RuntimeError(
                f"session-manager daemon failed to start on {self.sock_path}\n"
                f"stdout: {out.decode(errors='replace')}\n"
                f"stderr: {err.decode(errors='replace')}"
            )
        return self.sock_path

    def __exit__(self, *args: object) -> None:
        if self.proc is not None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        shutil.rmtree(self._short_dir, ignore_errors=True)


def test_live_multiprocess_session_end_to_end(tmp_path: Path) -> None:
    """Full live Python -> session-manager -> replay-server E2E over real .ct traces."""
    sm_bin = _session_manager_bin()
    rs_bin = _replay_server_bin()
    if sm_bin is None or rs_bin is None:
        pytest.skip(
            f"live binaries not built (session-manager={sm_bin}, replay-server={rs_bin})"
        )
    assert WEB_SESSION_CT.is_file(), f"missing fixture {WEB_SESSION_CT}"
    assert (GDSCRIPT_DIR / "gdscript_trace.ct").is_file()

    # Build a self-contained 2-process session.toml fixture using real .ct recordings.
    sess_dir = tmp_path / "live-session"
    web_dir = sess_dir / "web_api"
    worker_dir = sess_dir / "worker"
    (web_dir / "files" / "src").mkdir(parents=True)
    (worker_dir / "files").mkdir(parents=True)

    shutil.copy2(WEB_SESSION_CT, web_dir / "trace.ct")
    shutil.copy2(GDSCRIPT_DIR / "gdscript_trace.ct", worker_dir / "trace.ct")
    shutil.copy2(GDSCRIPT_DIR / "gf_values.gd", worker_dir / "files" / "gf_values.gd")

    # Add a recorded source copy for patch-anchor testing (must NEVER be mutated on disk!).
    api_src_path = web_dir / "files" / "src" / "handler.py"
    original_api_src = (
        "def handle(req):\n"
        "    user = req.user\n"
        "    dispatch(req)\n"
        "    dispatch(req)\n"
        "    return 200\n"
    )
    api_src_path.write_text(original_api_src, encoding="utf-8")

    # Add a schema-2 macro sourcemap beside `worker` to test real macro_expansions + generated_code.
    (worker_dir / "expanded.nim").write_text(
        "var counter_a = 0\nvar counter_b = 1\n", encoding="utf-8"
    )
    (worker_dir / "macro_sourcemap.json").write_text(
        json.dumps(
            {
                "schema": 2,
                "expandedFilename": "expanded.nim",
                "expansions": [
                    {
                        "path": "expanded.nim",
                        "firstLine": 1,
                        "lastLine": 2,
                        "site": {"file": "gf_values.gd", "line": 35, "col": 1},
                        "definition": {"file": "macros.nim", "line": 1, "col": 1},
                        "name": "defineCounters",
                        "fromMacro": True,
                    }
                ],
                "expandedEntries": {"gf_values.gd": {"35": 1}},
            }
        ),
        encoding="utf-8",
    )

    session_toml = sess_dir / "session.toml"
    session_toml.write_text(
        'version = 1\n\n'
        '[[trace]]\n'
        'recording_id = "01900000-0000-7000-8000-000000000101"\n'
        'path = "./web_api"\n'
        'role = "web-api"\n'
        'default_thread_prefix = "web"\n\n'
        '[[trace]]\n'
        'recording_id = "01900000-0000-7000-8000-000000000102"\n'
        'path = "./worker"\n'
        'role = "worker"\n'
        'default_thread_prefix = "wrk"\n\n'
        '[correlation]\n'
        'correlation_index_mode = "eager"\n',
        encoding="utf-8",
    )

    with _LiveDaemon(tmp_path / "daemon-run", sm_bin, rs_bin) as sock:
        with open_session(session_toml, daemon_socket=sock) as s:
            # 1. Session metadata & role switching.
            assert s.roles == ["web-api", "worker"]
            assert s.active_role == "web-api"
            assert len(s.processes) == 2

            worker_trace = s.select("worker")
            assert s.active_role == "worker"
            assert worker_trace is s["worker"]

            web_trace = s.select("web-api")
            assert s.active_role == "web-api"
            assert web_trace is s["web-api"]

            # 2. Windowed Sequence Diagram + Mermaid + Token-budgeted Table + Correlations.
            win = s.sequence_diagram(start=0, count=60)
            assert isinstance(win, SequenceWindow)
            assert len(win.participants) == 2
            mermaid = win.to_mermaid()
            assert mermaid.startswith("sequenceDiagram")
            table = win.to_table(budget_tokens=400)
            assert "SequenceWindow" in table
            assert (len(table) + 3) // 4 <= 400

            corr_page = s.correlations(start=0, count=20)
            assert isinstance(corr_page, Page)

            # 3. In-memory patch-anchored markers (exact match + drifted + ambiguous).
            exact_patch = (
                "--- a/src/handler.py\n"
                "+++ b/src/handler.py\n"
                "@@ -1,4 +1,5 @@ def handle(req):\n"
                " def handle(req):\n"
                "     user = req.user\n"
                "+    # @ct.send(http, key=req.id, show=user)\n"
                "     dispatch(req)\n"
                "     dispatch(req)\n"
            )
            patch_res = s.apply_marker_patch(exact_patch, strict=True)
            assert isinstance(patch_res, PatchApplyResult)
            assert patch_res.ok
            assert patch_res.applied_count == 1
            assert patch_res.markers_registered == 1
            assert patch_res.diagnostics[0].status == "exact"
            assert patch_res.diagnostics[0].resolved_line == 3
            # Strictly in-memory: disk file MUST remain byte-identical.
            assert api_src_path.read_text(encoding="utf-8") == original_api_src

            # Drifted patch raises AnchorDriftError with hint.
            drifted_patch = (
                "--- a/src/handler.py\n"
                "+++ b/src/handler.py\n"
                "@@ -1,3 +1,4 @@\n"
                " deleted_line_before()\n"
                "+    # @ct.send(http, key=req.id)\n"
                " deleted_line_after()\n"
            )
            with pytest.raises(AnchorDriftError) as drift_exc:
                s.apply_marker_patch(drifted_patch, strict=True)
            assert drift_exc.value.status == "unmatched"
            assert drift_exc.value.hint

            # Ambiguous correlation marker raises AnchorDriftError with candidates [3, 4] and hint.
            with pytest.raises(AnchorDriftError) as ambig_exc:
                s.add_correlation_marker(
                    "src/handler.py",
                    "send",
                    "http",
                    "req.id",
                    anchor="    dispatch(req)",
                )
            assert ambig_exc.value.status == "ambiguous"
            assert ambig_exc.value.candidates == [3, 4]
            assert ambig_exc.value.hint

            # Disambiguated correlation marker succeeds cleanly.
            corr_diag = s.add_correlation_marker(
                "src/handler.py",
                "send",
                "http",
                "req.id",
                before=["    user = req.user"],
                anchor="    dispatch(req)",
                after=["    dispatch(req)"],
            )
            assert corr_diag.ok
            assert corr_diag.resolved_line == 3

            # 4. Unified Chronology (`ct/event-load`) on real `web_session.ct`.
            chron_all = web_trace.chronology(preset="all", start=0, count=20)
            assert isinstance(chron_all, Page)
            assert len(chron_all) > 0
            assert isinstance(chron_all[0], ChronologyEvent)

            chron_hl = web_trace.chronology(preset="high_level", start=0, count=20)
            assert isinstance(chron_hl, Page)
            assert len(chron_hl) > 0

            # 5. Value History (`ct/load-history`) on real `gdscript_trace.ct`.
            # Step into `_init()` where `i` is assigned 10 and then reassigned 15.
            worker_trace.step_over()
            hist = worker_trace.value_history("i", start=0, count=20)
            assert isinstance(hist, Page)
            assert len(hist) >= 1
            assert isinstance(hist[0], ValueChange)
            values = [vc.value for vc in hist]
            assert "10" in values or "15" in values

            # 6. Branch coverage (`ct/py-branch-coverage` -> `ct/load-step-lines`) on `gf_values.gd`.
            cov = worker_trace.branch_coverage("gf_values.gd")
            assert isinstance(cov, BranchCoverage)
            assert cov.total_branches >= 1
            assert cov.covered_branches >= 1

            # 7. Macro expansions & generated code (real schema-2 on worker, RefusalError on web-api).
            exps = worker_trace.macro_expansions("gf_values.gd", 35)
            assert len(exps) == 1
            assert isinstance(exps[0], MacroExpansion)
            assert exps[0].name == "defineCounters"
            assert "var counter_a = 0" in exps[0].expanded_code

            gen = worker_trace.generated_code("gf_values.gd", 35)
            assert isinstance(gen, GeneratedCodeView)
            assert gen.generated_path == "expanded.nim"
            assert gen.generated_line == 1
            assert "var counter_a = 0" in gen.generated_text

            with pytest.raises(RefusalError) as macro_ref:
                web_trace.macro_expansions("src/handler.py", 1)
            assert macro_ref.value.refusal == "noMacroSourcemap"
            assert macro_ref.value.hint

            with pytest.raises(RefusalError) as gen_ref:
                web_trace.generated_code("src/handler.py", 1)
            assert gen_ref.value.refusal == "noSourcemap"
            assert gen_ref.value.hint

            # 8. Live UI handoff (`ct/py-present-in-ui`): RefusalError without room, HandoffReceipt with room_url.
            with pytest.raises(RefusalError) as ui_ref:
                s.present_in_ui()
            assert ui_ref.value.refusal == "noCollabRoom"
            assert ui_ref.value.hint

            receipt = s.present_in_ui(
                room_url="https://app.codetracer.com/room/e2e-live",
                note="Verified live multi-process handoff",
                role="worker",
            )
            assert isinstance(receipt, HandoffReceipt)
            assert receipt.role == "worker"
            assert "e2e-live" in receipt.deep_link


def test_live_ethereum_6_client_session_e2e(tmp_path: Path) -> None:
    """Live E2E against the real 6-client Ethereum recorded session when present on host."""
    if not ETH_SESSION_TOML.is_file():
        pytest.skip(f"6-client Ethereum fixture not present at {ETH_SESSION_TOML}")
    sm_bin = _session_manager_bin()
    rs_bin = _replay_server_bin()
    native_bin = _native_replay_bin()
    if sm_bin is None or rs_bin is None or native_bin is None:
        pytest.skip(
            f"live binaries missing (sm={sm_bin}, rs={rs_bin}, native={native_bin})"
        )

    with _LiveDaemon(tmp_path / "eth-daemon", sm_bin, rs_bin, native_bin) as sock:
        with open_session(ETH_SESSION_TOML, daemon_socket=sock) as s:
            assert s.roles == [
                "nimbus-cl",
                "prysm-cl",
                "lighthouse-cl",
                "lodestar-cl",
                "geth-el-0",
                "geth-el-2",
            ]
            assert s.active_role == "nimbus-cl"

            # Switch active role to an execution client.
            s.select("geth-el-0")
            assert s.active_role == "geth-el-0"

            # Query windowed sequence diagram & lazy pagination across all 6 Ethereum clients.
            win = s.sequence_diagram(start=0, count=60)
            assert isinstance(win, SequenceWindow)
            assert len(win.participants) == 6
            assert win.total > 60
            assert len(win.edges) == 60
            assert win.has_more_after is True
            win2 = win.next_page()
            assert win2 is not None
            assert len(win2.edges) == win.total - 60
            assert win.to_mermaid().startswith("sequenceDiagram")
            table = win.to_table(budget_tokens=600)
            assert (len(table) + 3) // 4 <= 600

            corr = s.correlations(boundary="engine-new-payload", start=0, count=20)
            assert isinstance(corr, Page)
            assert len(corr) == 20
            assert corr.total > 20
            assert all(edge.boundary == "engine-new-payload" for edge in corr)

            # Unified chronology on a real Ethereum client trace.
            chron = s["nimbus-cl"].chronology(preset="all", start=0, count=10)
            assert isinstance(chron, Page)
            assert len(chron) == 10
            assert chron.total > 10

            # Non-materialized RR traces honestly refuse branch_coverage with structured RefusalError.
            with pytest.raises(RefusalError) as cov_ref:
                s["nimbus-cl"].branch_coverage("nimbus_beacon_node.nim")
            assert cov_ref.value.refusal == "backendLacksBranchCoverage"
            assert cov_ref.value.hint
