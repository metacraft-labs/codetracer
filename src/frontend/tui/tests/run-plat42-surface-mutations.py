#!/usr/bin/env python3
"""PLAT-42 — the mutation harness for the four editor surfaces.

Each arm plants ONE defect in how a surface is DERIVED or DRAWN and requires
the PLAT-42 suites to go RED with the failure the first run recorded
(`plat42-surface-mutation-because.json`, `--derive`). The gate's own words set
the arms: *"a surface that draws on every row must fail"* — each surface has a
draw-everywhere arm — plus the two law killers (LAW-E1: a degraded surface
rendered as absent; LAW-E2: the inline value drawn as an overlay that does not
reflow), the two media's flow painting, the terminal host's inline-value
wiring, the event delivery the flow window rides on, the execution band and
one-line rows the window reading depends on, and the shipped terminal's
per-line status (`:break` through the engine, and the `:` path that must not
pump after it).

The discipline is PLAT-43's harness's: committed control digests over subjects
AND suites (§16c); the needle scan gates re-recording (§39a); `because` derived
from a run; rc 124 is a hang (§1); per-arm restore verification; one declared
behaviour-preserving survivor.

The suites graded here run in-process against real recordings (`calc`,
`noir_space_ship`) and a real `replay-server`; the committed-record suites
(`test_plat42_surfaces`, `test_plat42_window`, `test_plat42_frame_budget`)
read measurements of the shipped binary and cannot see a source mutation, so
they are not graders — they are re-measured by their lanes.

Usage:
    run-plat42-surface-mutations.py [--only P1,F2] [--derive]
    run-plat42-surface-mutations.py --needle-scan
    run-plat42-surface-mutations.py --record-control-hashes
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[4]
HERE = Path(__file__).resolve().parent
CONTROL = HERE / "plat42-surface-mutation-control.sha256"
BECAUSE = HERE / "plat42-surface-mutation-because.json"
NIMCACHE = Path(os.environ.get("TMPDIR", "/tmp")) / "plat42-mutations"
# The windowed shim the GPUI suites load: `$ISONIM_GPUI_SHIM_DIR` when set (a
# worktree whose isonim-gpui is a `-pin` checkout), else the sibling's.
SHIM = Path(os.environ.get("ISONIM_GPUI_SHIM_DIR",
                           str(REPO.parent / "isonim-gpui/rust/target/debug")))
TIMEOUT = 3600

SURFACE = "src/frontend/view_vocabulary/editor_surface.nim"
LEAVES = "src/frontend/gpui/app/leaves.nim"
PANE = "src/frontend/tui/app/views/source_pane.nim"
HOST = "src/frontend/tui/host/tui_session.nim"
STDIO = "src/frontend/viewmodel/backend/stdio_backend.nim"
RUNTIME = "src/frontend/tui/app/runtime.nim"
RULE = "src/common/flow_line_rule.nim"
FLOWVM = "src/frontend/viewmodel/viewmodels/flow_vm.nim"
SESSION = "src/frontend/viewmodel/headless_session.nim"
BREAKPOINTS = "src/frontend/viewmodel/sdk/breakpoints.nim"

LAWS = "src/frontend/tui/tests/test_plat42_laws.nim"
FLOW_TERM = "src/frontend/tui/tests/test_plat42_flow_overlay_terminal.nim"
VALUES_TERM = "src/frontend/tui/tests/test_plat42_inline_values_terminal.nim"
FACTS = "src/frontend/viewmodel/tests/unit/test_flow_line_facts.nim"
EDITING = "src/frontend/gpui/tests/test_gpui_editing_surface.nim"
LINE_TERM = "src/frontend/tui/tests/test_plat42_line_status_terminal.nim"

SUBJECTS = [SURFACE, LEAVES, PANE, HOST, STDIO, RULE, FLOWVM, RUNTIME, SESSION,
            BREAKPOINTS]
SUITES = [LAWS, FLOW_TERM, VALUES_TERM, FACTS, EDITING, LINE_TERM]

ARMS = [
    # --- a surface drawn on EVERY row -------------------------------------
    ("P1", SURFACE, "  if held and result.pointer == eptExecution:",
     "  if held:", [EDITING],
     "inline values drawn on every held row, not only the execution line"),
    ("B1", LEAVES,
     "  if row.pointer == eptExecution:\n    r.setStyle(column, \"background\", ExecutionRowBand)",
     "  if true:\n    r.setStyle(column, \"background\", ExecutionRowBand)",
     [LAWS], "the execution band drawn on every row"),
    ("F1", RULE, "      return true\n", "      return true\n  return true\n",
     [FACTS], "every line of the function dimmed as a declined arm"),
    # --- LAW-E1's killer: degraded rendered as absent ----------------------
    ("E1", SURFACE,
     "    result.support[ecLineStatus] = esDegraded\n"
     "  if contract.mutable and not mutableHere:",
     "    result.support[ecLineStatus] = esAbsent\n"
     "  if contract.mutable and not mutableHere:",
     [LAWS], "a producerless gutter reported as absent instead of degraded"),
    # --- LAW-E2's killer: the inline value as an overlay -------------------
    # E2 RE-AIMED 2026-12-01: #879 (`aa65626bc`) paints the values at their
    # document column less the view's left (`visAnnotCol`), so they scroll
    # with the source. The defect is unchanged: the value at the code's own
    # column, over the code.
    ("E2", PANE,
     "                g.paint(row, codeCol + max(0, visAnnotCol), fitted,",
     "                g.paint(row, codeCol, fitted,",
     [LAWS], "the terminal paints the value at a fixed column over the code"),
    # E3 RE-AIMED 2026-10-17: the redesign places the chips ABSOLUTELY, as
    # the desktop's flow does (`calc(<line length>ch + 1ch)`), so "made
    # absolute" is no longer the overlay — the old mutation was a no-op and
    # SURVIVED. LAW-E2's claim now rests on the computed `left`: the defect
    # pins every chip at one fixed x, whatever the code's length.
    ("E3", LEAVES,
     "    r.setStyle(ann, \"left\", $(int(round(float(row.text.runeLen + 1) *",
     "    r.setStyle(ann, \"left\", $(int(round(float(40) *",
     [LAWS], "GPUI draws the value at a fixed x over the code: no reflow"),
    # W1 RE-AIMED 2026-10-17: the redesign's other rows (calltrace, event
    # log, file tree) are `nowrap` too, so the one-line needle occurred four
    # times; it now quotes `renderEditorRow`'s comment line above it.
    ("W1", LEAVES,
     '  # it (`test_plat42_window.nim`).\n  r.setStyle(el, "white-space", "nowrap")',
     '  # it (`test_plat42_window.nim`).\n  discard',
     [LAWS], "GPUI rows soft-wrap again: one line takes the rows below it"),
    # --- per-line status on the shipped terminal ---------------------------
    ("L1", HOST, "    points = s.points,\n", "", [LINE_TERM],
     "the host passes no breakpoints to the pane again"),
    # MOVED 2026-09-23: PLAT-40 moved the terminal's breakpoint toggle into
    # the session both native front-ends share, so the arm follows it there.
    # RE-AIMED 2026-10-05: `toggleBreakpoint` builds `anchors` (every held
    # breakpoint, column breakpoints keep their column) and hands them to
    # `sendBreakpoints` since PLAT-50; the `sendBreakpointLines(path, lines,
    # …)` line this needle named is gone, and the scan said so.
    # The toggle is planned by the shared producer (`sdk/breakpoints`), which
    # the headless session sends: dropping the file's other breakpoints from
    # the plan is the same defect as sending only the toggled line.
    ("L2", BREAKPOINTS,
     "    else: result.add sp\n  if not removing:\n",
     "    else: discard sp\n  if not removing:\n",
     [LINE_TERM],
     "a toggle sends only its own line: setBreakpoints clears the others"),
    ("L3", RUNTIME,
     "    outcome.awaitsMove = movesTheDebugger(outcome.action)",
     "    outcome.awaitsMove = true", [LINE_TERM],
     "the `:` path pumps for a move after :break"),
    # --- the flow overlay's two paintings ----------------------------------
    ("F2", LEAVES, "    r.setStyle(code, \"opacity\", FlowNotTakenOpacity)",
     "    discard", [LAWS], "GPUI does not dim a not-taken line"),
    ("F3", PANE, "      if line in model.notTakenLines and shown > 0:",
     "      if false:", [FLOW_TERM], "the terminal does not dim a not-taken line"),
    # F4 RE-AIMED 2026-10-23 (HSF-D5): the facts are read off the decoded
    # window (`flowLineFactsOf(windows[0])`, the same rule over the same
    # view) instead of a second private parse of the wire.
    ("F4", FLOWVM, "  vm.styledLines.val = flowLineFactsOf(windows[0])",
     "  vm.styledLines.val = @[]", [FACTS, FLOW_TERM],
     "the flow window's per-line facts are discarded again (PLAT22-PG2)"),
    # S1 RE-AIMED 2026-11-02 (PLAT-58 re-grade, §32a): the subscriber list and
    # the delivery loop moved out of `toBackendService` into the transport's
    # own `deliverPendingEvents`, which `send` and the headless session's
    # explicit drains both call. Silencing only `send`'s call would leave the
    # other drains delivering, so the arm now drops the one hand-off every
    # path shares: the subscriber is never called with the event.
    ("S1", STDIO, "          handler(envelope)", "          discard", [FLOW_TERM],
     "the native transport stops handing the engine's events to subscribers"),
    # --- PG3: the terminal host's inline values ----------------------------
    # RE-AIMED 2026-09-23 (PLAT-29, §32a): the values reach the pane through
    # the stop-reconciled `InlineValueGate`, bound to `values` a few lines up,
    # so the line that hands them over is `inlineValues = values)`. RE-RUN,
    # not only re-recorded.
    # RE-AIMED 2026-10-17: the host hands the pane the FLOW's values per
    # line (`flowValuesByLine`, the rule GPUI's surface calls) after the
    # names in scope, so the line that closes the call is `lineValues =
    # flowValues)`; dropping it puts the terminal back on the execution-line-
    # only rule GPUI no longer draws.
    ("V1", HOST,
     "    lineValues = flowValues)",
     "    lineValues = initTable[int, seq[EditorValue]]())", [VALUES_TERM],
     "the shipped terminal draws the flow's values on no line again"),
    # --- the declared survivor ---------------------------------------------
    ("N1", RULE, "      return true\n", "      return (true)\n", [FACTS],
     "behaviour-preserving: the DECLARED SURVIVOR"),
]
DECLARED_SURVIVORS = {"N1"}


def sha(rel):
    return hashlib.sha256((REPO / rel).read_bytes()).hexdigest()


def lane_flags(lane):
    return subprocess.run(
        ["bash", "-c", ". ci/lib/test-lane-files.sh >/dev/null 2>&1 && "
                       f"test_lane_extra_flags {lane}"],
        cwd=REPO, capture_output=True, text=True, check=True).stdout.split()


def suite_flags(suite):
    """The owning lane's flags, read rather than spelled (§30)."""
    if suite.startswith("src/frontend/tui/"):
        return lane_flags("tui")
    if suite.startswith("src/frontend/gpui/"):
        return lane_flags("gpui-shell")
    return ["--path:src/frontend/viewmodel"]


def needle_scan():
    ok = True
    seen = {}
    for arm_id, rel, find, *_ in ARMS:
        text = (REPO / rel).read_text()
        n = text.count(find)
        if n != 1:
            print(f"  NEEDLE FAIL {arm_id}: {n} occurrence(s) in {rel}")
            ok = False
            continue
        end = text.index(find) + len(find)
        if not find.endswith("\n") and end < len(text) and text[end] not in "\r\n":
            print(f"  NEEDLE FAIL {arm_id}: does not end at a line end")
            ok = False
        seen.setdefault((rel, find), []).append(arm_id)
    for key, ids in seen.items():
        if len(ids) > 1 and not set(ids) <= ({"F1", "N1"}):
            print(f"  NEEDLE FAIL: arms {ids} share one needle")
            ok = False
    print(f"needle scan: {len(ARMS)} arm(s), "
          f"{'every find occurs exactly once' if ok else 'FAILED'}")
    return ok


def record_controls():
    if not needle_scan():
        print("REFUSED: re-recording now would certify an unaimed arm (§39a).")
        return 1
    with open(CONTROL, "w") as f:
        f.write("# Control digests for run-plat42-surface-mutations.py — the\n"
                "# subjects AND the suites the arms are graded by (§16c).\n"
                "# Refreshed with --record-control-hashes, gated by the needle\n"
                "# scan (§39a).\n")
        for rel in SUBJECTS + SUITES:
            f.write(f"{sha(rel)}  {rel}\n")
    print(f"recorded {len(SUBJECTS) + len(SUITES)} control digests")
    return 0


def controls_match():
    if not CONTROL.exists():
        print("NO CONTROL DIGESTS — run --record-control-hashes first.")
        return False
    ok = True
    for line in CONTROL.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        digest, rel = line.split("  ", 1)
        if sha(rel) != digest:
            print(f"CONTROL DIGEST MOVED: {rel}")
            ok = False
    return ok


def run_suite(suite):
    NIMCACHE.mkdir(parents=True, exist_ok=True)
    stem = Path(suite).stem
    cmd = ["nim", "c", "-r", "--hints:off", "--warnings:off",
           f"--nimcache:{NIMCACHE}/{stem}", f"-o:{NIMCACHE}/{stem}.out"] + \
        suite_flags(suite) + [suite]
    base = SUITE_ENV.get(suite, os.environ)
    env = dict(base, LD_LIBRARY_PATH=str(SHIM) + ":" +
               base.get("LD_LIBRARY_PATH", ""),
               CODETRACER_REPO_ROOT=str(REPO))
    try:
        p = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True,
                           timeout=TIMEOUT, env=env)
    except subprocess.TimeoutExpired:
        return "HUNG", ""
    out = (p.stdout or "") + (p.stderr or "")
    if p.returncode == 124:
        return "HUNG", ""
    failures = [ln.strip().split("Check failed: ", 1)[1]
                for ln in out.splitlines() if "Check failed: " in ln]
    if p.returncode == 0:
        return "GREEN", ""
    if not failures and "Error:" in out and "[OK]" not in out:
        # A run that could not start is not one that did not compile (ci/lib/harness_guard.py).
        return classify_unfinished_run(out), out[-600:]
    return "RED", failures[0] if failures else ""


def compile_suite(suite, out):
    """`suite` compiled to `out`, not run: (ok, the compiler's output)."""
    NIMCACHE.mkdir(parents=True, exist_ok=True)
    stem = Path(suite).stem
    cmd = ["nim", "c", "--hints:off", "--warnings:off",
           f"--nimcache:{NIMCACHE}/{stem}-schemata", f"-o:{out}"] + \
        suite_flags(suite) + [suite]
    p = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True,
                       timeout=TIMEOUT)
    return p.returncode == 0, (p.stdout or "") + (p.stderr or "")


def run_binary(binary, mutant, suite=None):
    """A compiled suite run with `CT_MUTANT=<mutant>` ("" for none), read as
    `run_suite` reads a run."""
    base = SUITE_ENV.get(suite, os.environ)
    env = dict(base, LD_LIBRARY_PATH=str(SHIM) + ":" +
               base.get("LD_LIBRARY_PATH", ""),
               CODETRACER_REPO_ROOT=str(REPO))
    env.pop("CT_MUTANT", None)
    if mutant:
        env["CT_MUTANT"] = mutant
    try:
        p = subprocess.run([str(binary)], cwd=REPO, capture_output=True,
                           text=True, timeout=TIMEOUT, env=env)
    except subprocess.TimeoutExpired:
        return "HUNG", ""
    out = (p.stdout or "") + (p.stderr or "")
    if p.returncode == 124:
        return "HUNG", ""
    failures = [ln.strip().split("Check failed: ", 1)[1]
                for ln in out.splitlines() if "Check failed: " in ln]
    if p.returncode == 0:
        return "GREEN", ""
    return "RED", failures[0] if failures else ""


sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402
from harness_guard import run_log_tag, start_run_log  # noqa: E402
from harness_guard import shim_suite_envs  # noqa: E402

# The suites that load isonim-gpui's shim IN THE TEST PROCESS, by the lane
# that owns each. They run with that lane's run library path
# (`test_lane_run_library_path`), and a shim that is not built is a refusal,
# not a run that could not start (`ci/lib/harness_guard.py`).
SHIM_SUITES = {LAWS: "tui", EDITING: "gpui-shell"}
SUITE_ENV = {}


def prepare_suite_env():
    envs, why = shim_suite_envs(SHIM_SUITES, root=REPO)
    if envs is None:
        print(f"REFUSING TO RUN: {why}")
        return False
    SUITE_ENV.update(envs)
    return True
from harness_guard import classify_unfinished_run, UNFINISHED_RUN  # noqa: E402
import mutant_schemata  # noqa: E402


def schemata_binaries(selected):
    """MUTANT SCHEMATA (`ci/lib/mutant_schemata.py`): every selected arm
    compiled into ONE build of each suite, behind `CT_MUTANT`. Answers
    {suite: (binary, the arm ids switched into it)}. An arm a suite's build
    could not switch is graded the per-arm way. The unswitched build must be
    GREEN, so the switches change nothing until one is turned on."""
    arms = [mutant_schemata.Arm(a[0], a[1], a[2], a[3], tuple(a[4]))
            for a in selected]
    built = {}
    for s in sorted({x for a in selected for x in a[4]}):
        out = NIMCACHE / (Path(s).stem + ".schemata.out")
        pl, ok, log = mutant_schemata.build(
            REPO, arms, lambda: compile_suite(s, out))
        if not ok:
            print(f"  schemata: {s} does not build; its arms go per-arm\n"
                  f"{log[-600:]}")
            continue
        v, detail = run_binary(out, "", s)
        if v != "GREEN":
            print(f"  schemata: {s}'s unswitched build is {v} ({detail}); its "
                  "arms go per-arm")
            continue
        if pl.dropped:
            print(f"  schemata: {s}: per-arm for {sorted(pl.dropped)}")
        built[s] = (out, set(pl.switched))
    return built


def grade_mark(arm_id, verdict, first, because, derive):
    """(as required?, the mark printed) for one arm's verdict."""
    if arm_id in DECLARED_SURVIVORS:
        ok = verdict == "GREEN"
        return ok, ("SURVIVED (declared)" if ok else f"MISDIRECTED ({verdict})")
    if verdict == "RED":
        want = because.get(arm_id)
        ok = derive or want is None or want == first
        return ok, ("KILLED" if ok else f"KILLED BY THE WRONG CHECK: {first!r}")
    return False, (verdict if verdict != "GREEN" else "SURVIVED — NOT ENFORCED")


def main():
    # AN UNDECLARED ARM ID, OR AN EMPTY `--only=`, IS REFUSED before anything
    # is touched (`ci/lib/harness_guard.py`).
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    # Every suite run of this grade is kept, so a failure carries its own
    # evidence (ci/lib/harness_guard.py).
    start_run_log(globals())
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--needle-scan", action="store_true")
    ap.add_argument("--derive", action="store_true")
    ap.add_argument("--record-control-hashes", action="store_true")
    ap.add_argument("--per-arm", action="store_true",
                    help="rebuild every arm instead of one schemata build")
    a = ap.parse_args()
    os.chdir(REPO)
    if a.needle_scan:
        return 0 if needle_scan() else 1
    if a.record_control_hashes:
        return record_controls()
    if not needle_scan() or not controls_match():
        print("the tree is not at the control bytes; nothing was mutated.")
        return 3
    if not prepare_suite_env():
        return 2
    for s in SUITES:
        v, detail = run_suite(s)
        if v != "GREEN":
            print(f"ABORT: baseline {s} is {v}: {detail}")
            return 1
    print("baseline GREEN")
    because = json.loads(BECAUSE.read_text()) if BECAUSE.exists() else {}
    only = set(filter(None, a.only.split(",")))
    digests = {rel: sha(rel) for rel in SUBJECTS}
    derived, bad = {}, []
    selected = [arm for arm in ARMS if not only or arm[0] in only]
    schemata = {} if a.per_arm else schemata_binaries(selected)
    for arm_id, rel, find, replace, suites, what in selected:
        run_log_tag(arm_id)
        verdict, first = "GREEN", ""
        if suites and all(s in schemata and arm_id in schemata[s][1]
                          for s in suites):
            for s in suites:
                v, detail = run_binary(schemata[s][0], arm_id, s)
                if v == "HUNG":
                    verdict, first = v, detail
                    break
                if v == "RED" and verdict == "GREEN":
                    verdict, first = "RED", detail
            derived[arm_id] = first
            ok, mark = grade_mark(arm_id, verdict, first, because, a.derive)
            print(f"  {arm_id:<4} {mark:<30} {what}  [schemata]")
            if not ok:
                bad.append(arm_id)
            continue
        path = REPO / rel
        backup = path.with_suffix(path.suffix + ".plat42bak")
        shutil.copy2(path, backup)
        try:
            path.write_text(path.read_text().replace(find, replace, 1))
            for s in suites:
                v, detail = run_suite(s)
                if v in ("HUNG", *UNFINISHED_RUN):
                    verdict, first = v, detail
                    break
                if v == "RED" and verdict == "GREEN":
                    verdict, first = "RED", detail
        finally:
            shutil.move(backup, path)
            if sha(rel) != digests[rel]:
                print(f"ABORT: restore of {rel} failed after {arm_id}.")
                return 1
        derived[arm_id] = first
        ok, mark = grade_mark(arm_id, verdict, first, because, a.derive)
        if verdict in UNFINISHED_RUN:
            print(first)
        print(f"  {arm_id:<4} {mark:<30} {what}")
        if not ok:
            bad.append(arm_id)
    if a.derive:
        merged = dict(because)
        merged.update({k: v for k, v in derived.items()
                       if k not in DECLARED_SURVIVORS})
        BECAUSE.write_text(json.dumps(merged, indent=2, sort_keys=True) + "\n")
        print(f"derived {len(derived)} because line(s)")
    for rel in SUBJECTS:
        if sha(rel) != digests[rel]:
            print(f"FAIL: {rel} does not match its digest at exit.")
            return 1
    print(f"RESULT: {len(bad)} arm(s) not as required: {', '.join(bad) or '-'}")
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
