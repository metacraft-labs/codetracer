#!/usr/bin/env python3
"""The mutation harness for the debugger toolbar's production and experimental marks.

`debug_control_marks_test.nim` asserts both `ProductionControlMarks` (`ControlMarks`)
and `ExperimentalTransportControlMarks`: rotational pairing, rule fidelity and the D-69 step
marks' highlighted target line on the production strip, plus mirror symmetry, vertical depth cue, horizontal
direction cue, skip-to-start composition, and `1.0..1.2` stroke-weight bounds on
the experimental set. Each arm breaks ONE property and requires the suite to go RED.
"""
import hashlib
import os
import shutil
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", ".."))
MARKS = "src/frontend/viewmodel/views/debug_control_marks.nim"
SUITE = "src/tests/gui/tests/debug-controls/debug_control_marks_test.nim"

CONTROL_HASHES = {MARKS: None}

TIMEOUT = 900


def sha(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


ARMS = [
    (
        "P1", "production reverse-next 180-deg rotation",
        MARKS,
        '  ReverseNextRulePath = "M1.5 1.65625H14.5"',
        '  ReverseNextRulePath = "M1.5 14.3438H14.5"',
        "reverse-next's rule sits at the bottom instead of rotating 180 degrees to the top.",
    ),
    (
        "P2", "production step-out highlights its target line",
        MARKS,
        '                        highlighted(StepOutTargetPath),',
        '                        drawn(StepOutTargetPath),',
        "step-out's target line loses its highlight, so the step no longer shows where it lands (D-69).",
    ),
    (
        "P3", "production reverse step-in lands on the indented line above",
        MARKS,
        '  ReverseStepInTargetPath = "M15 0.5L7 0.5"',
        '  ReverseStepInTargetPath = "M15 15.5L7 15.5"',
        "reverse step-in's target line moves to the bottom, reading as a forward step.",
    ),
    (
        "G1", "experimental reverse = forward mirrored",
        MARKS,
        '  ExpReverseNextArcPath = "M13 9.5C13 3.5 3 3.5 3 9.5"',
        '  ExpReverseNextArcPath = "M3 9.5C3 3.5 13 3.5 13 9.5"',
        "experimental reverse-next's arc runs left to right like next's.",
    ),
    (
        "G2", "experimental step out points up",
        MARKS,
        '  ExpStepOutHeadPath = "M8.75 5.75L11 3.5L13.25 5.75"',
        '  ExpStepOutHeadPath = "M8.75 1.25L11 3.5L13.25 1.25"',
        "experimental step out's head points down instead of up.",
    ),
    (
        "G3", "experimental pair is not its own mirror",
        MARKS,
        '  ExpContinueTrianglePath = "M6.5 3.5L13 8L6.5 12.5Z"',
        '  ExpContinueTrianglePath = "M5 3.5L11 3.5L11 12.5L5 12.5Z"',
        "experimental continue's triangle becomes a symmetric box.",
    ),
    (
        "G4", "experimental run-to-entry is skip-to-start",
        MARKS,
        '  ExpRunToEntryTrianglePaths = ["M8.5 3.5L4 8L8.5 12.5Z", "M13.5 3.5L9 8L13.5 12.5Z"]',
        '  ExpRunToEntryTrianglePaths = ["M4 3.5L8.5 8L4 12.5Z", "M9 3.5L13.5 8L9 12.5Z"]',
        "experimental run-to-entry's triangles point right, away from the bar.",
    ),
    (
        "G5", "experimental stroke weight stays in 1.0..1.2",
        MARKS,
        '  ExperimentalStrokeWidth* = "1.1"',
        '  ExperimentalStrokeWidth* = "1.5"',
        "experimental transport marks revert to heavy 1.5px strokes instead of matching production line weight.",
    ),
]

DECLARED_SURVIVORS = set()


def run_suite():
    """Returns (verdict, tail). verdict in {GREEN, RED, HUNG}."""
    cmd = [
        "nim", "c", "-r", "--hints:off", "--warnings:off",
        "--path:src/frontend/viewmodel",
        "--nimcache:nimcache/marks-mut",
        "-o:build/debug_control_marks_mut",
        SUITE,
    ]
    try:
        p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        return "HUNG", "timed out after %ds" % TIMEOUT
    out = (p.stdout or "") + (p.stderr or "")
    tail = "\n".join(out.strip().splitlines()[-4:])
    if p.returncode == 124:
        return "HUNG", tail
    return ("GREEN" if p.returncode == 0 else "RED"), tail


def scan_needles():
    """Every needle occurs EXACTLY ONCE and ends at a line end."""
    ok = True
    for arm_id, _, path, needle, _, _ in ARMS:
        with open(os.path.join(ROOT, path)) as f:
            text = f.read()
        n = text.count(needle)
        if n != 1:
            print(f"  NEEDLE FAIL {arm_id}: {n} occurrences in {path} (want 1)")
            ok = False
            continue
        idx = text.index(needle)
        end = idx + len(needle)
        if end < len(text) and text[end] not in "\n\r":
            print(f"  NEEDLE FAIL {arm_id}: does not end at a line end in {path}")
            ok = False
    return ok


sys.path.insert(0, os.path.join(ROOT, "ci", "lib"))
from harness_guard import run_log_tag, start_run_log  # noqa: E402


def main():
    if sys.argv[1:]:
        print(f"unknown argument(s): {sys.argv[1:]}; this harness takes none")
        return 2
    os.chdir(ROOT)
    # Every suite run of this grade is kept, so a failure carries its own
    # evidence (ci/lib/harness_guard.py).
    start_run_log(globals())
    print("=== transport marks mutation harness ===\n")

    for path in CONTROL_HASHES:
        CONTROL_HASHES[path] = sha(path)
    print(f"control hashes recorded for {len(CONTROL_HASHES)} subjects")

    print("\n--- needle scan (BEFORE any patching) ---")
    if not scan_needles():
        print("\nABORT: the needle scan failed. Arms would be silently unkillable.")
        return 1
    print(f"  OK: all {len(ARMS)} needles unique and line-terminated")

    print("\n--- baseline ---")
    verdict, tail = run_suite()
    if verdict != "GREEN":
        print(f"ABORT: the unmutated suite is {verdict}, not GREEN.\n{tail}")
        return 1
    print("  baseline GREEN")

    killed, survived, hung, misdirected = [], [], [], []
    for arm_id, law, path, needle, repl, because in ARMS:
        run_log_tag(arm_id)
        full = os.path.join(ROOT, path)
        backup = full + ".marksbak"
        shutil.copy2(full, backup)
        try:
            with open(full) as f:
                text = f.read()
            with open(full, "w") as f:
                f.write(text.replace(needle, repl, 1))
            verdict, tail = run_suite()
        finally:
            shutil.move(backup, full)
            if sha(path) != CONTROL_HASHES[path]:
                print(f"\nABORT: restore of {path} did not reproduce its hash "
                      f"after arm {arm_id}. The tree is poisoned; stopping.")
                return 1

        expect_survive = arm_id in DECLARED_SURVIVORS
        if verdict == "HUNG":
            hung.append(arm_id)
            mark = "HUNG"
        elif verdict == "RED" and not expect_survive:
            killed.append(arm_id)
            mark = "KILLED"
        elif verdict == "GREEN" and expect_survive:
            survived.append(arm_id)
            mark = "SURVIVED (declared)"
        elif verdict == "GREEN":
            survived.append(arm_id)
            mark = "SURVIVED — THE LAW IS NOT ENFORCED"
        else:
            misdirected.append(arm_id)
            mark = "MISDIRECTED (declared survivor went red)"
        print(f"  {arm_id:<9} {law:<40} {mark}")
        if mark.startswith("SURVIVED — "):
            print(f"      because: {because}")

    print("\n=== RESULT ===")
    expected_kills = len(ARMS) - len(DECLARED_SURVIVORS)
    print(f"{len(killed)} of {expected_kills} KILLED; "
          f"{len(survived)} survived ({len(DECLARED_SURVIVORS)} declared); "
          f"{len(hung)} hung; {len(misdirected)} misdirected")

    for path in CONTROL_HASHES:
        if sha(path) != CONTROL_HASHES[path]:
            print(f"FAIL: {path} does not match its control hash at exit.")
            return 1
    print("all control hashes match at exit")

    return 0 if (len(killed) == expected_kills and not hung and not misdirected) else 1


if __name__ == "__main__":
    sys.exit(main())
