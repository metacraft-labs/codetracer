#!/usr/bin/env python3
"""DM-M3 / DM-M4 — the mutation harness for the Scratchpad's pinned moments
(`Scratchpad-Pane.md` DM-AREQ3, Call Trace's "Remember Moment" DM-AREQ4) and
the editor menu's line motions and live hints (`Editor-Pane.md` DM-AREQ5).

Every arm is a COMPILE-TIME DEFINE planted in the product's own source (each
names the defect it plants where it is declared), so an arm touches no file:
the harness builds the suite that must catch it with `-d:<define>` and runs
it. The baseline — the same suites built WITHOUT any define — must be GREEN
and must name every killer case [OK]; each arm must then turn its killer case
RED ([FAILED]). Three verdicts per arm (Verification-Harness-Traps §1):

  * `killed`          — the named killer case reported [FAILED];
  * `SURVIVED`        — the run finished and the killer case was [OK];
  * `HARNESS-FAILURE` — the suite did not compile, printed no result lines,
    or did not run the killer case at all. A run that prints nothing is never
    a kill.

No mocks: both suites run the product's ViewModels and `HeadlessDebugSession`
against a REAL `replay-server` — the in-repo materialized trace, a Python loop
recorded with the real recorder, and the in-repo C rr recording replayed by
`ct-native-replay` (on a hybrid Intel CPU, run this harness confined to the
P-cores, e.g. `taskset -c 0-15`, as the rr harnesses do).

Usage (from the repository root, inside the dev shell):

    python3 src/frontend/viewmodel/tests/run-dm-m3-m4-mutations.py
    python3 ... --only=M3-TICKS,M4-GESTURES
    python3 ... --list

Environment: `REPLAY_SERVER_BIN` (else the checkout's build),
`CODETRACER_CT_NATIVE_REPLAY_CMD` (else the `codetracer-native-backend`
sibling's build), the Python recorder (`CODETRACER_PYTHON_INTERPRETER`, else
`.python-recorder-venv`). `CT_DM_MUTATION_NIMCACHE` relocates the build
directory (default: the temporary directory).
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402

REFOCUS = "src/frontend/viewmodel/tests/unit/test_scratchpad_moment_refocus_vm.nim"
MOTIONS = ("src/frontend/viewmodel/tests/unit/"
           "test_editor_context_menu_line_motions_vm.nim")
CLICKS = "src/frontend/viewmodel/tests/unit/test_plat50_click_models.nim"
SUITES = [REFOCUS, MOTIONS, CLICKS]

# The killer cases, spelled once.
K_PIN = "test_scratchpad_moment_pin_and_refocus_e2e"
K_FLOW = "test_scratchpad_flow_iteration_pins_keep_their_own_moments"
K_SHARED = "test_scratchpad_remembered_call_sharing_a_tick_lands_in_its_frame"
K_HINTS = "every line motion, every hint the router's (default CUA)"
K_CLICK_MENU = "the editor's menu on a plain line: every entry enabled"


@dataclass(frozen=True)
class Arm:
    id: str
    define: str
    suite: str
    killer: str
    why: str


ARMS = [
    Arm("M3-TICKS", "dmM3FalsifyDropMomentTicks", REFOCUS, K_PIN,
        "every refocus is sent without the pinned tick "
        "(moment_jumps.momentJumpRequest)"),
    Arm("M3-CALLKEY", "dmM3FalsifyDropMomentCallKey", REFOCUS, K_PIN,
        "every moment is pinned without its frame identity "
        "(moment_jumps.pinnedKey)"),
    Arm("M3-FLOWSTOP", "dmM3FalsifyFlowPinAtCurrentStop", REFOCUS, K_FLOW,
        "a flow value's menu forgets its step's moment, so the pin is the "
        "current stop's (pane_clicks.flowValueContextMenu)"),
    Arm("M3-DEPTH", "dmM3FalsifyDropFrameDepth", REFOCUS, K_SHARED,
        "a call jump names no depth, so of the frames sharing a tick the "
        "outermost is named (moment_jumps.calltraceJumpArgs)"),
    Arm("M4-LITERAL", "dmM4FalsifyHardcodedRunToCursorHint", MOTIONS, K_HINTS,
        "Run to Cursor's hint is the old literal, not the router's chord "
        "(editor_line_motions.editorLineMotionEntries)"),
    Arm("M4-NOREVERSE", "dmM4FalsifyOmitReverseRunToCursor", MOTIONS, K_HINTS,
        "Reverse Run to Cursor is not offered "
        "(editor_line_motions.editorLineMotionEntries)"),
    Arm("M4-GESTURES", "dmM4FalsifyDropGestureHints", MOTIONS, K_HINTS,
        "the documented pointer gestures dropped from the hints "
        "(editor_line_motions.editorMenuHint)"),
    Arm("M4-GESTURES-P50", "dmM4FalsifyDropGestureHints", CLICKS, K_CLICK_MENU,
        "the same gestures dropped, seen by the shared menu model's suite"),
]

RESULT = re.compile(r"^\s*(?:\x1b\[[0-9;]*m)*\[(OK|FAILED)\]\s*"
                    r"(?:\x1b\[[0-9;]*m)*\s*(.*?)\s*$")
TIMEOUT = int(os.environ.get("CT_DM_MUTATION_TIMEOUT", "1800"))


def nimcache_root() -> Path:
    base = os.environ.get("CT_DM_MUTATION_NIMCACHE")
    root = Path(base) if base else \
        Path(tempfile.gettempdir()) / f"dm-m3-m4-mutations-{os.getuid()}"
    root.mkdir(parents=True, exist_ok=True)
    return root


def lane_flags(lane: str) -> list:
    """The lane's flags, read from `ci/lib/test-lane-files.sh`, never spelled
    here (Verification-Harness-Traps §14)."""
    return subprocess.run(
        ["bash", "-c", ". ci/lib/test-lane-files.sh >/dev/null 2>&1 && "
         f"test_lane_extra_flags {lane}"],
        cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()


def suite_env() -> dict:
    env = dict(os.environ)
    env["CODETRACER_REPO_ROOT"] = str(ROOT)
    if not env.get("REPLAY_SERVER_BIN"):
        built = ROOT / "src/db-backend/target/debug/replay-server"
        if built.exists():
            env["REPLAY_SERVER_BIN"] = str(built)
    if not env.get("CODETRACER_CT_NATIVE_REPLAY_CMD"):
        sibling = (ROOT.parent / "codetracer-native-backend" / "target" /
                   "debug" / "ct-native-replay")
        if sibling.exists():
            env["CODETRACER_CT_NATIVE_REPLAY_CMD"] = str(sibling)
    # Tests never touch the user's own CodeTracer state (AGENTS.md).
    env["CODETRACER_HOME"] = tempfile.mkdtemp(prefix="dm-m3-m4-home-")
    return env


@dataclass
class Run:
    compiled: bool
    passed: list
    failed: list
    output: str


def run_suite(suite: str, define: str = "") -> Run:
    """Build `suite` (with `-d:define` when given) and run it; the result
    lines are what grade it."""
    stem = Path(suite).stem
    tag = define or "baseline"
    out_dir = nimcache_root() / f"{stem}-{tag}"
    binary = nimcache_root() / f"{stem}-{tag}.bin"
    cmd = (["nim", "c", "--hints:off", "--warnings:off",
            f"--nimcache:{out_dir}", f"-o:{binary}"] +
           lane_flags("vm-unit") + (["-d:" + define] if define else []) +
           [suite])
    build = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           timeout=TIMEOUT)
    if build.returncode != 0:
        return Run(False, [], [], build.stdout + build.stderr)
    try:
        proc = subprocess.run([str(binary)], cwd=ROOT, capture_output=True,
                              text=True, timeout=TIMEOUT, env=suite_env(),
                              errors="replace")
        out = proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as e:
        out = f"HUNG after {TIMEOUT}s: {e}"
    passed, failed = [], []
    for line in out.splitlines():
        m = RESULT.match(line)
        if m:
            (passed if m.group(1) == "OK" else failed).append(m.group(2))
    return Run(True, passed, failed, out)


def tail(text: str, n: int = 25) -> str:
    return "\n".join("      " + l for l in text.splitlines()[-n:])


def main(argv: list) -> int:
    only = set()
    list_only = False
    for a in argv:
        if a == "--list":
            list_only = True
        elif a.startswith("--only="):
            only |= {s for s in a[len("--only="):].split(",") if s}
        elif a.startswith("-"):
            print(f"error: unknown argument: {a} (expected --list, --only=ID[,ID], or arm IDs)",
                  file=sys.stderr)
            return 2
        else:
            only.add(a)
    refused = refuse_undeclared_arms(argv, globals())
    if refused:
        return refused
    if list_only:
        for arm in ARMS:
            print(f"{arm.id:<16} -d:{arm.define:<38} {Path(arm.suite).name} :: "
                  f"{arm.killer}\n{'':16} {arm.why}")
        return 0
    wanted = [a for a in ARMS if not only or a.id in only]

    print("== baseline (no define): every suite GREEN, every killer case [OK] ==")
    for suite in sorted({a.suite for a in wanted}):
        base = run_suite(suite)
        killers = sorted({a.killer for a in wanted if a.suite == suite})
        missing = [k for k in killers if k not in base.passed]
        if not base.compiled or base.failed or missing or not base.passed:
            print(f"BASELINE NOT GREEN: {suite}")
            print(f"  compiled={base.compiled} ok={len(base.passed)} "
                  f"failed={base.failed} killers-not-ok={missing}")
            print(tail(base.output))
            return 1
        print(f"  {Path(suite).name}: {len(base.passed)} case(s) [OK], "
              f"0 failed")

    print("\n== arms: each must turn its killer case RED ==")
    killed = problems = 0
    for arm in wanted:
        res = run_suite(arm.suite, arm.define)
        if not res.compiled:
            verdict, note = "HARNESS-FAILURE", "the mutant did not compile"
        elif arm.killer in res.failed:
            verdict, note = "killed", arm.killer
        elif arm.killer in res.passed:
            verdict, note = "SURVIVED", f"{arm.killer} stayed [OK]"
        else:
            verdict, note = "HARNESS-FAILURE", "the killer case never ran"
        if verdict == "killed":
            killed += 1
        else:
            problems += 1
            print(tail(res.output))
        print(f"{arm.id:<16} {verdict:<16} -d:{arm.define} :: {note}")
        sys.stdout.flush()
    print(f"\n{killed}/{len(wanted)} killed, {problems} problem(s)")
    return 0 if problems == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
