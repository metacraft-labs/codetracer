#!/usr/bin/env python3
"""run-plat22-mutations.py — PLAT-22's mutation harness: the GPUI editing
surface.

## THE MACHINERY IS PLAT-20's, REUSED RATHER THAN RE-DERIVED

Everything below the arm table — the lock, the needle scan, the digest gate,
the `because` derivation, the seven verdicts, the behaviour-preserving control
per arm — is `run-plat20-mutations.py`'s, copied deliberately. A second harness
IMPLEMENTATION is Verification-Harness-Traps §14 one level up, and §14a is the
entry about what re-derivation costs: *"the problem was solved, in this
repository, in a file the second author had read."*

What is new here is TWO CHECKS the copied machinery gained, both from defects
measured on this milestone:

* **A `find` or `control_find` must END AT A LINE END** (PLAT-21's rule,
  adopted). Every control works by appending a comment marker to a matched
  fragment, so a needle that is a PREFIX of a longer line comments out the rest
  of that line and the "behaviour-preserving" control stops being
  behaviour-preserving. PLAT-21 scored 16 of 17 on exactly that.
* **`SUITE_CMD` reads the LANE's flags rather than repeating them.** PLAT-20's
  harness carried `--path:src/frontend/viewmodel` for a suite that links
  `isonim_tui`, and the link therefore failed with `ld: cannot find
  -ltree-sitter` outside the nix dev shell — two of its fourteen arms, INCLUDING
  ITS LOAD-BEARING ONE, scored `DID-NOT-COMPILE`. Measured 2026-09-16 and fixed
  in that harness; this one inherits the fixed shape.

## WHAT IT GRADES

PLAT-22's subject is an EDITOR wired to the shared ViewModels, so the arms fall
into four groups and the groups are the milestone's own four criteria:

  * the EXECUTION POINTER   — E2, U3
  * PER-LINE STATUS         — E1, E11
  * INLINE VALUES           — E3, E8
  * the FLOW OVERLAY        — E4

…plus the two things this milestone had to repair in the product to make any of
them reach a user (E9, E12), the escape's medium (E5), edit mode's contract
(E6, E10, U1) and the never-a-blank rule (E7, U2).

## THREE ARMS ARE UNDECLARED

U1, U2 and U3 are planted against this milestone's own evidence rather than
against its deliverable list. That is the only part of a harness that can find
something its author did not already know, and on the last seven milestones it
has.

## AND TWO MORE CAME FROM THE VERIFICATION PASS, 2026-09-16

E13 and E14 were planted as UNDECLARED arms by the verification pass and both
SURVIVED the 10-case, 307-assertion suite this harness had been recorded
against. They are declared here now, and both repairs are in the SUITE rather
than in the product — neither found a defect in the editor, both found a claim
the evidence could not tell from its opposite:

  * E13 — `provenanceOf(savUnverified)` answering `epVerified`, i.e. the editor
    certifying bytes nobody recorded. Verification-Harness-Traps §7a: the rule
    is quoted verbatim in `editor_rows.EditorProvenance`'s header and was
    asserted nowhere.
  * E14 — the pane no longer stating which mode's source it shows. §4d: the
    case DID assert it, with `contract.statement in textContent(root)`, and the
    read-only notice quotes the statement verbatim — so the containment was
    satisfied by prose ABOUT the thing while the thing was gone.

*Eight of seventeen arm-runs have now survived a first graded run on this
milestone, and every one of those repairs has been in the evidence.*

Usage:
    run-plat22-mutations.py                      # grade every arm
    run-plat22-mutations.py --only E5,U2
    run-plat22-mutations.py --needle-scan
    run-plat22-mutations.py --derive             # re-derive every `because`
    run-plat22-mutations.py --record-control-hashes
"""

import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parents[4]
HARNESS_DIR = Path(__file__).resolve().parent

# --- subjects ---------------------------------------------------------------
ROWS = "src/common/view_vocabulary/editor_rows.nim"
SURFACE = "src/frontend/view_vocabulary/editor_surface.nim"
LEAVES = "src/frontend/gpui/app/leaves.nim"
HAPP = "src/frontend/headless_app/headless_app.nim"
UISEL = "src/ct/ui_selection.nim"
SB = "src/frontend/tui/app/source_binding.nim"

# --- the suites the arms are graded against ---------------------------------
# §16c: these are NOT mutation subjects and they are in TOUCHED anyway, because
# a change that touches only a suite invalidates every arm graded against it
# while producing no overlap signal at all in a harness whose TOUCHED names
# subjects only.
SUITE_EDIT = "src/frontend/gpui/tests/test_gpui_editing_surface.nim"
SUITE_UISEL = "src/ct/ui_selection_test.nim"
SUITE_MARK = "src/frontend/tui/tests/test_editor_mark_agreement.nim"

TOUCHED = [ROWS, SURFACE, LEAVES, HAPP, UISEL, SB, SUITE_EDIT, SUITE_UISEL,
           SUITE_MARK]

CONTROL_HASHES = HARNESS_DIR / "plat22-mutation-control.sha256"
BECAUSE_FILE = HARNESS_DIR / "plat22-mutation-because.json"
LOCK_FILE = REPO / "build" / "plat22-mutations.lock"
NIMCACHE = REPO / "build" / "plat22mut"


def _tui_link_flags() -> list[str]:
    """The `--passL:` flags the lane gives a suite that links isonim-tui.

    Read from the file `scripts/build-tui-grammars.sh` writes and
    `ci/lib/test-lane-files.sh` reads, never copied — §14. One suite of this
    harness links isonim-tui (`test_editor_mark_agreement.nim`, the `tui`
    lane's), and it also needs the lane's grammar archive define, which
    `SUITE_CMD` adds beside these: without it the link names isonim-tui's own
    archive, which nothing here builds. PLAT-20's harness learned the
    flags-from-one-place lesson the expensive way.
    """
    path = REPO / "build" / "grammars" / "tui-link-flags.txt"
    if not path.exists():
        return []
    return [f"--passL:{flag}" for flag in path.read_text().split()]


SUITE_CMD = {
    # The `gpui-shell` lane's flags, from `ci/lib/test-lane-files.sh`: no
    # `isonim_tui` flags at all, which is the lane's whole point and which
    # `test_gpui_shell_split.nim` asserts from inside.
    SUITE_EDIT: ["--path:src/frontend/viewmodel"],
    SUITE_UISEL: ["--mm:refc"],
    # The `tui` lane's suite that renders the same points through both
    # front-ends: isonim-tui's painter AND the GPUI shim.
    SUITE_MARK: ["--path:src/frontend/viewmodel",
                 "-d:isonimTuiGrammarArchive=" +
                 str(REPO / "build" / "grammars" /
                     "libcodetracer_tui_grammars.a")] + _tui_link_flags(),
}


@dataclass
class Arm:
    name: str
    path: str
    find: str
    replace: str
    suite: str
    kills: str
    control_find: str
    control_replace: str
    note: str
    because: str = ""
    extra_kills: list = field(default_factory=list)


# The one control fragment per subject, appended to rather than invented per
# arm: a behaviour-preserving control is a second quotation of the same file,
# and one shared spelling per file is one thing to keep aimed instead of
# fifteen. Each ends AT A LINE END, which the needle scan now enforces.
CTL = {
    ROWS: ("func isWordChar(c: char): bool =",
           "func isWordChar(c: char): bool =  ## ctl"),
    SURFACE: ("func degradedMessageFor*(state: PaneDegradation): string =",
              "func degradedMessageFor*(state: PaneDegradation): string =  ## ctl"),
    LEAVES: ("proc slotPath(leaf: GpuiLeaf): string =",
             "proc slotPath(leaf: GpuiLeaf): string =  ## ctl"),
    HAPP: ("proc activatePane*(slot: HeadlessSessionSlot; kind: PaneKind): bool =",
           "proc activatePane*(slot: HeadlessSessionSlot; kind: PaneKind): bool =  ## ctl"),
    UISEL: ("func gapMessage(command: string; frontEnd: UiFrontEnd; gap: string): string =",
            "func gapMessage(command: string; frontEnd: UiFrontEnd; gap: string): string =  ## ctl"),
    SB: ("proc columnMarksForFile*(points: openArray[SourcePoint];",
         "proc columnMarksForFile*(points: openArray[SourcePoint];  ## ctl"),
}


ARMS = [
    # ------------------------------------------------------------------
    # PER-LINE STATUS
    # ------------------------------------------------------------------
    Arm("E1", ROWS,
        "      if p.enabled:\n        sawArmed = true",
        "      if p.enabled:\n        sawTracepoint = true",
        SUITE_EDIT,
        "PER-LINE STATUS comes from the points, and a breakpoint beats a tracepoint",
        CTL[ROWS][0], CTL[ROWS][1],
        "A BREAKPOINT STOPS RUNNING THE PROGRAM AND A TRACEPOINT DOES NOT, so "
        "a line carrying both must show the one that stops. The two existing "
        "front-ends resolved this two different ways — the terminal by an "
        "emission ORDER that `markFor`'s last-wins consumed, the web by "
        "writing both divs and letting CSS decide — and a third front-end was "
        "about to pick a third. The precedence is a ranking here so a medium "
        "cannot get it wrong by drawing in a different order."),

    Arm("E15", ROWS,
        "    elif sawTracepoint: emTracepoint\n    elif sawDisabled: emBreakpointDisabled",
        "    elif sawDisabled: emBreakpointDisabled\n    elif sawTracepoint: emTracepoint",
        SUITE_MARK,
        "the GPUI window draws the ranking's mark on every line",
        CTL[ROWS][0], CTL[ROWS][1],
        "THE CASE THE TWO FRONT-ENDS DISAGREED ON, decided the other way: a "
        "disabled breakpoint outranks a tracepoint. Both front-ends read this "
        "function now, so they still AGREE with each other under the arm — "
        "the agreement case stays green — and only the table written in the "
        "suite, independent of `markFor`, can see the ranking move (§22)."),

    Arm("E16", SB,
        "  of emTracepoint: gmTracepoint",
        "  of emTracepoint: gmBreakpointDisabled",
        SUITE_MARK,
        "the terminal draws the ranking's mark on every line",
        CTL[SB][0], CTL[SB][1],
        "THE TERMINAL'S GLYPH FOR THE SHARED MARK IS WRONG: a tracepoint is "
        "painted `○`. The GPUI window is untouched, so this is the arm that "
        "proves the terminal half is read off the PAINTED pane rather than off "
        "the shared function."),

    Arm("E17", SB,
        "    if p.path == path and p.line > 0 and p.line notin lines:",
        "    if p.path == path and p.line > 0:",
        SUITE_MARK,
        "the two front-ends agree on every line, including the one they disagreed on",
        CTL[SB][0], CTL[SB][1],
        "A LINE CARRYING THREE POINTS IS EMITTED THREE TIMES. Every mark is "
        "the same mark, so the pane's last-wins read draws the right glyph "
        "and both drawing cases stay green; only the one-mark-per-line "
        "assertion sees the binding go back to emitting one entry per point, "
        "which is the shape the old order rule needed."),

    Arm("E11", SURFACE,
        "  if points.len == 0:\n    result.support[ecLineStatus] = esDegraded\n\n  let values = inlineValuesOf(state, budget)",
        "  let values = inlineValuesOf(state, budget)",
        SUITE_EDIT,
        "PER-LINE STATUS comes from the points, and a breakpoint beats a tracepoint",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "THE UNFILED DEGRADATION. `PointListVM.points` has no backend "
        "producer, so a surface handed none draws a CLEAN GUTTER — and a clean "
        "gutter is indistinguishable from a file with no breakpoints in it. "
        "Reporting `esRendered` because the MECHANISM works is precisely the "
        "claim `FiledEditorGaps[pgMarksHaveNoProducer]` exists to stop being "
        "made, and this arm is what makes the register's `taken == filed` "
        "assertion carry weight rather than describe itself."),

    # ------------------------------------------------------------------
    # THE EXECUTION POINTER
    # ------------------------------------------------------------------
    Arm("E2", ROWS,
        "  elif executionLine > 0 and line == executionLine: eptExecution",
        "  elif executionLine > 0: eptExecution",
        SUITE_EDIT,
        "the EXECUTION POINTER comes from the ViewModel and the rendering follows it",
        CTL[ROWS][0], CTL[ROWS][1],
        "EVERY ROW BECOMES THE EXECUTION LINE. The positive half of the case "
        "— 'the pointer is on line N' — stays GREEN under this, because line N "
        "really does carry it. Only the NEGATIVE twin (`pointing == 1`) sees "
        "it. That is §4a's emptied subject in its usual costume: nothing is "
        "empty, the count never moves, and what was emptied is the VARIETY "
        "inside the set."),

    # ------------------------------------------------------------------
    # INLINE VALUES
    # ------------------------------------------------------------------
    Arm("E3", ROWS,
        "    if beforeOk and afterOk:\n      return true",
        "    return true",
        SUITE_EDIT,
        "INLINE VALUES are presented at the GPUI ROW budget, on the execution line only",
        CTL[ROWS][0], CTL[ROWS][1],
        "WHOLE-WORD BECOMES SUBSTRING, so `sum` matches `summary` and a value "
        "is attached to the wrong identifier. A value on the wrong name is a "
        "STALE value by another route, and stale is worse than absent because "
        "it is indistinguishable from correct."),

    Arm("E8", SURFACE,
        "      else: presentText(v.presented, budget).strip()",
        "      else: v.value.strip()",
        SUITE_EDIT,
        "INLINE VALUES are presented at the GPUI ROW budget, on the execution line only",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "THE PLAT-2 ARM. `Variable.value` is ONE rendering at ONE budget — "
        "`tuiValueBudget`, somebody else's — and using it is exactly the 'two "
        "spellings of one value in one pane' PLAT-2's own risk names. The "
        "budget this front-end declares is `gpuiRowBudget()`, and until this "
        "milestone that function had no production caller at all."),

    # ------------------------------------------------------------------
    # THE FLOW OVERLAY
    # ------------------------------------------------------------------
    Arm("E4", SURFACE,
        "      of flskUnknown: return efsUnknown\n  efsUnknown",
        "      of flskUnknown: return efsUnknown\n  efsTaken",
        SUITE_EDIT,
        "PLAT-22's four concerns are four, and the filed register agrees with a RUN",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "THE OVERCLAIM. `efsTaken` means 'this line ran in the loaded flow "
        "window', and a line `FlowVM.styledLines` carries no entry for is one "
        "the window makes no claim about — a line with no step of its own, or "
        "one outside the displayed function. An overlay that answered "
        "`efsTaken` for every such line would be telling a "
        "user the program executed lines it never reached, which is the "
        "strongest form of a debugger lying."),

    # ------------------------------------------------------------------
    # THE ESCAPE'S MEDIUM
    # ------------------------------------------------------------------
    Arm("E5", LEAVES,
        "  if escape.isNil or escape.nativeMedium != GpuiMedium or\n     surface.medium != GpuiMedium:",
        "  if escape.isNil:",
        SUITE_EDIT,
        "an escape naming ANOTHER front-end is refused, and the refusal names both",
        CTL[LEAVES][0], CTL[LEAVES][1],
        "`vocabulary.nativeEscape`'s own doc comment says it is built "
        "deliberately so that a caller writing one HAS SAID which front-end it "
        "is for — and until PLAT-22 nothing anywhere read the answer. PLAT-21's "
        "verification planted an arm that hardcoded the node's medium to "
        "'terminal' while the `PaneView` still said 'gpui', and it SURVIVED "
        "three suites: `grep -rn nativeMedium` over all of them returned "
        "nothing. This is that field given a production reader."),

    # ------------------------------------------------------------------
    # EDIT MODE — a PRODUCT mode, not a front-end feature
    # ------------------------------------------------------------------
    Arm("E6", SURFACE,
        "  result.mutable = contract.mutable and mutableHere",
        "  result.mutable = contract.mutable",
        SUITE_EDIT,
        "EDIT mode reaches this front-end, reads the CORE's contract, and says what it cannot do",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "THE FRONT-END CLAIMS A CAPABILITY IT DOES NOT HAVE. The core's "
        "contract says edit mode is mutable and this medium has no text "
        "buffer; answering the contract's value alone is a surface telling "
        "every caller the user may type into it. The opposite failure — "
        "rewriting the contract to `false` — is the two-dimensions-into-one "
        "collapse PLAT-16 is written against, which is why the surface carries "
        "BOTH and reports the disagreement."),

    Arm("E10", UISEL,
        "      var gpuiEditHandoff = @[\"--edit\"]",
        "      var gpuiEditHandoff: seq[string] = @[]",
        SUITE_UISEL,
        "`--ui=gpui` inherits every refusal `--ui=tui` has, and names ITSELF",
        CTL[UISEL][0], CTL[UISEL][1],
        "THE FLAG BECOMES DECORATION. Without `--edit` the positional reaches "
        "`codetracer-gpui` as a RECORDING, and the front-end refuses it for "
        "not being a recording — a true diagnosis of the wrong question, "
        "which is the failure `ui-selection.md` §4.1 draws its per-front-end "
        "messages against."),

    # ------------------------------------------------------------------
    # NEVER A BLANK
    # ------------------------------------------------------------------
    # RE-AIMED 2026-10-03, `PLAT35-F3`. The claim and the mutation are
    # unchanged; the line they are aimed at moved. `renderEditorRow` used to
    # inline the placeholder decision at the `createTextNode` call:
    #     r.createTextNode(if row.held: row.text else: EditorLoadingText))
    # The horizontal-scroll fix lifted that decision into `leaves
    # .drawnCodeText`, so the call site now reads
    # `r.createTextNode(dropColumns(drawnCodeText(row), skipCols)))` and the
    # old needle occurs ZERO times — which the needle scan caught by name
    # (`E7: find occurs 0 times`) rather than letting the arm run unaimed.
    # The arm is now aimed at `drawnCodeText`'s body, which is where the
    # decision lives, and it discards the placeholder exactly as before.
    Arm("E7", LEAVES,
        "  if row.held: row.text else: EditorLoadingText",
        "  row.text",
        SUITE_EDIT,
        "a line the window does not hold renders a PLACEHOLDER, never a blank",
        CTL[LEAVES][0], CTL[LEAVES][1],
        "`SourceVM`'s SECOND CONTRACT, thrown away at the last step. Its own "
        "header: *'an empty-string default is exactly how a source pane "
        "silently renders blank, and a blank pane over a working debugger is "
        "indistinguishable from a file of blank lines.'* The VM answers "
        "`srkRequest` correctly, the surface carries `held = false` correctly, "
        "and the renderer discards both."),

    # ------------------------------------------------------------------
    # THE TWO PRODUCT REPAIRS THIS MILESTONE HAD TO MAKE
    # ------------------------------------------------------------------
    Arm("E9", HAPP,
        "    if not adopt.isNil: adopt",
        "    if false: adopt",
        SUITE_EDIT,
        "THE SHIPPED BINARY draws the editor — Tier 2, through --report-plan",
        CTL[HAPP][0], CTL[HAPP][1],
        "RESTORES THE DEFECT THIS MILESTONE FOUND IN THE SHIPPED BINARY. "
        "Without `adopt`, `openSession` builds a SECOND `DebuggerSession` over "
        "the same transport — `dspCreated`, panel VMs nil, a store nothing "
        "writes to — so `codetracer-gpui` drew '— waiting for the session to "
        "launch' on all five panes of a real `calc` recording while the "
        "process held a live debugger.\n\n"
        "IT IS GRADED BY THE TIER-2 CASE AND BY NOTHING ELSE, which is the "
        "point: every Tier-1 case in this file stays green under it, because "
        "each builds its own surface from ViewModels it took straight from the "
        "session. `main.nim` is compiled by no suite (§7b), so only a case "
        "that runs the BINARY can see this."),

    Arm("E12", LEAVES,
        "      let drewData = renderPaneView(r, node, leaf, GpuiPanelBudget)",
        "      let drewData = true",
        SUITE_EDIT,
        "THE SHIPPED BINARY draws the editor — Tier 2, through --report-plan",
        CTL[LEAVES][0], CTL[LEAVES][1],
        "RESTORES PLAT-21's STATE: the binary draws a pane's NAME instead of "
        "its view. PLAT-21 wrote every debugger pane once in the vocabulary "
        "and a third binding to render them, measured both through three "
        "renderers on a real recording — and nothing in the shipped binary "
        "called either. That is the fifth recording of 'has no production "
        "caller' in this campaign, and this arm is what keeps it from being a "
        "sixth."),

    # ------------------------------------------------------------------
    # UNDECLARED — planted against this milestone's own evidence
    # ------------------------------------------------------------------
    # RE-POINTED BY PLAT-34 ON 2026-09-20 (§32). The needle was the trailing
    # -line trim written out in `editorSurfaceForProject`'s own body, and that
    # body no longer has one: PLAT-28 had already declared the decision as
    # `row_projection.TrailingLinePolicy`, and PLAT-34 removed the third
    # spelling by having this function PASS the policy instead of applying it.
    # The arm is aimed at the argument now — the same defect (a four-line file
    # reports five), decided at the site that now decides it, still in this
    # harness's own subject.
    Arm("U1", SURFACE,
        "                           trailing = tlpDropFinalEmpty, showCaret = false)",
        "                           trailing = tlpKeep, showCaret = false)",
        SUITE_EDIT,
        "EDIT mode reaches this front-end, reads the CORE's contract, and says what it cannot do",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "UNDECLARED. Every text file ends in a newline, so `splitLines` yields "
        "a final empty element and a four-line file reports five. It is a "
        "one-off that no assertion about the POINTER or the MARKS would ever "
        "see, and it is the number a user counts. Three editors disagreeing "
        "about how long a file is would be found by a user rather than by a "
        "suite, which is why the trim is in the shared derivation and not in a "
        "medium."),

    Arm("U2", LEAVES,
        "    if leaf.kind == glkBuiltin and leaf.builtin == paneEditor:",
        "    if leaf.kind == glkBuiltin and leaf.builtin == paneFlow:",
        SUITE_EDIT,
        "EDIT mode reaches this front-end, reads the CORE's contract, and says what it cannot do",
        CTL[LEAVES][0], CTL[LEAVES][1],
        "(KILLER MOVED 2026-10-17: the redesigned window redraws the editor's "
        "rows itself after the leaf is rendered (`main.redrawEditorRows`), so "
        "the Tier-2 plan no longer shows a leaf that took the wrong branch and "
        "the arm SURVIVED there; the edit-mode case now renders the editor's "
        "leaf, not live, through `renderLeaf` and requires the surface.) "
        "UNDECLARED, AND IT RESTORES A DEFECT THIS MILESTONE MEASURED ON THE "
        "BINARY. Deciding the editor by `leaf.live` rather than by the surface "
        "made `ct edit --ui=gpui <project>` draw 'Editor — waiting for the "
        "session to launch' over a project it had already read off the disk: "
        "`live` asks whether a REPLAY SESSION built a ViewModel, and edit mode "
        "deliberately has no replay session. Pointing the branch at a "
        "different pane is the same loss with the arm aimed at the ORDER "
        "rather than at the predicate."),

    Arm("U3", SURFACE,
        "  if held and result.pointer == eptExecution:\n    result.values = valuesForLine(text, values)",
        "  if held:\n    result.values = valuesForLine(text, values)",
        SUITE_EDIT,
        "INLINE VALUES are presented at the GPUI ROW budget, on the execution line only",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "UNDECLARED. The values a ViewModel reports are the values in scope AT "
        "THE STOP. Attaching them to every line that mentions the name puts "
        "the value of `x` at the stop beside a line thirty above it that has "
        "not run yet — a stale value with extra steps, and one that looks "
        "more helpful than the correct rendering, which is why nobody would "
        "report it as a bug."),

    # ------------------------------------------------------------------
    # ADDED BY THE VERIFICATION PASS, 2026-09-16 — two undeclared arms
    # SURVIVED the 10-case, 307-assertion suite, and these are them.
    # ------------------------------------------------------------------
    Arm("E13", SURFACE,
        "  of savVerified: epVerified\n  of savUnverified: epUnverified\n  of savAbsent: epAbsent",
        "  of savVerified: epVerified\n  of savUnverified: epVerified\n  of savAbsent: epAbsent",
        SUITE_EDIT,
        "PROVENANCE reaches the rendered tree, and the three availabilities are three",
        CTL[SURFACE][0], CTL[SURFACE][1],
        "THE EDITOR CERTIFIES BYTES NOBODY RECORDED. CTUI-5's rule is quoted "
        "verbatim in `editor_rows.EditorProvenance`'s own header — *'a file "
        "served savUnverified must not look identical to one served "
        "savVerified. CTUI-4 fought hard for this distinction; do not render "
        "it away'* — and until 2026-09-16 NOTHING in this suite could tell it "
        "from its opposite: this mutation left all ten cases and all 307 "
        "assertions green. Verification-Harness-Traps §7a, in its exact shape. "
        "The case that kills it asserts the three availabilities reach the "
        "RENDERED tree as three different answers, which is the only form an "
        "equality against `provenanceOf` could not have satisfied for free."),

    Arm("E14", LEAVES,
        "  if surface.sourceStatement.len > 0:",
        "  if false and surface.sourceStatement.len > 0:",
        SUITE_EDIT,
        "EDIT mode reaches this front-end, reads the CORE's contract, and says what it cannot do",
        CTL[LEAVES][0], CTL[LEAVES][1],
        "THE PANE STOPS SAYING WHICH MODE'S SOURCE IT IS SHOWING — §2's "
        "Requirement, *'always, not only when they differ'* — and it SURVIVED "
        "on 2026-09-16, over a case that already asserted the statement on the "
        "rendered tree. The check was `contract.statement in "
        "textContent(root)`, and the read-only NOTICE quotes the statement "
        "verbatim, so the containment was satisfied by prose ABOUT the thing "
        "while the thing was gone: Verification-Harness-Traps §4d, arriving "
        "through a suite rather than through a gate. `exactTextNodes` is the "
        "repair — an element whose text IS the statement, which only the "
        "statement's own div can be."),
]
# ---------------------------------------------------------------------------
# plumbing
# ---------------------------------------------------------------------------

def digest(rel: str) -> str:
    return hashlib.sha256((REPO / rel).read_bytes()).hexdigest()


def take_lock():
    """`flock` BEFORE any digest (§14d's corollary).

    A second run in the same worktree legitimately takes the lock; while it
    holds it the tree on disk carries one arm's mutation, and any digest taken
    in that window blesses a mutated file. `rm -f` of the lock file is not
    cleanup — `flock` is on the inode — so the handle is held for the whole
    run and never unlinked.
    """
    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    LOCK_FILE.touch(exist_ok=True)
    fh = open(LOCK_FILE, "r+")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("REFUSED: another run holds the lock. Nothing was mutated.")
        sys.exit(3)
    return fh


def resolve_replay_server() -> Path | None:
    """The `replay-server` the suite will spawn, or None when none is built.

    `src/common/replay_server_path.nim` is the AUTHORITY for this order; it is
    restated here only because Python cannot import Nim. Keep the two in step:
    `$REPLAY_SERVER_BIN` (when it names a file), `$CT_BUILD_OUT_ROOT/bin`, then
    `$CODETRACER_BUILD_DIR/bin` (both relative to the checkout or absolute),
    then `src/build-<config>-repro/bin`
    (`<config>` = `$CODETRACER_CONFIG`, default `debug`), then cargo's
    `target/debug` and `target/release`. Each is tested for the FILE: the
    an output directory can exist, empty, on a checkout that was never built.
    """
    exe = "replay-server.exe" if os.name == "nt" else "replay-server"
    candidates: list[Path] = []
    override = os.environ.get("REPLAY_SERVER_BIN", "")
    if override:
        candidates.append(Path(override))
    for var in ("CT_BUILD_OUT_ROOT", "CODETRACER_BUILD_DIR"):
        tree = os.environ.get(var, "")
        if tree:
            candidates.append((REPO / tree) / "bin" / exe)  # absolute wins
    config = os.environ.get("CODETRACER_CONFIG", "") or "debug"
    candidates += [
        REPO / "src" / f"build-{config}-repro" / "bin" / exe,
        REPO / "src" / "db-backend" / "target" / "debug" / exe,
        REPO / "src" / "db-backend" / "target" / "release" / exe,
    ]
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def check_replay_server_runnable() -> bool:
    """Refuse to grade when the suite's `replay-server` cannot be executed.

    **PLAT-22 residue 13, closed by PLAT-23.** Every case in
    `test_gpui_editing_surface.nim` spawns a real `replay-server`, and the
    binary `native_host.findReplayServer` picks (`resolve_replay_server`
    below; PLAT-23 measured the tup tree's
    `src/build-debug/bin/replay-server`) resolves `libmcr_emulator.so` through
    neither an rpath nor `CT_LD_LIBRARY_PATH`. Without the emulator's build
    directory on `LD_LIBRARY_PATH` the suite is RED on an UNMUTATED tree, and
    the harness scored **5 of 15** with eight `MIS-ATTRIBUTED` and two
    `CONTROL-HARNESS-FAILURE` — a clean tree reported as broken, and nothing in
    the output naming the reason.

    That is §12b applied to a tally rather than to a timing: *a harness whose
    verdict depends on an input it does not name can be believed when it is
    wrong.* The dangerous direction is not the red — it is that a CI
    configuration without the variable would report a number, and the number
    would look like a measurement.

    The remedy is the one the residue named: **refuse to start rather than
    grade**. It is a refusal and not an `os.environ` fix-up, because a harness
    that silently repairs its own environment is a harness whose result is
    again about something it has not stated: the suite must be run in the
    environment the operator chose, and told so when that environment cannot
    run it.

    PLAT-23 also measured that this is NOT only a harness problem. The SHIPPED
    `codetracer-gpui` fails the same way on this host — `rc=1`,
    `DapStdioBackend: the debug adapter closed its output stream mid-header` —
    so the product carries the dependency too. The product at least FAILS,
    which is why the residue is a harness residue; this check gives the harness
    the same property.
    """
    binary = resolve_replay_server()
    if binary is None:
        print("REFUSED: no replay-server is built (the search order of "
              "src/common/replay_server_path.nim found nothing), so every case "
              "that spawns one would fail on an UNMUTATED tree and every arm "
              "would score MIS-ATTRIBUTED. Nothing was mutated.")
        return False
    p = subprocess.run(["ldd", str(binary)], capture_output=True, text=True)
    missing = [ln.strip() for ln in p.stdout.splitlines() if "not found" in ln]
    if missing:
        print("REFUSED: %s cannot resolve %d shared librar%s:"
              % (binary, len(missing), "y" if len(missing) == 1 else "ies"))
        for ln in missing:
            print("    " + ln)
        print("  The suite spawns this binary, so it would be RED on an "
              "UNMUTATED tree and every arm would score MIS-ATTRIBUTED "
              "against a control that never passed. Put the directory holding "
              "the missing librar%s on LD_LIBRARY_PATH and re-run."
              % ("y" if len(missing) == 1 else "ies"))
        print("  Nothing was mutated. (PLAT-22 residue 13.)")
        return False
    return True


def _ends_at_line_end(text: str, needle: str) -> tuple[bool, str]:
    """Does `needle` end where its line ends in `text`?

    PLAT-21's second needle check, adopted. Every control here works by
    APPENDING a comment marker to a matched fragment, so a needle that is a
    PREFIX of a longer line comments out the rest of that line: the subject
    stops compiling, the killer case prints no verdict, and the harness reports
    a fourth verdict that reads like a flake. PLAT-21's first graded run scored
    16 of 17 on exactly that, and the defect is STATIC, so it is checked
    statically.

    Applied to `find` as well as to `control_find`, which PLAT-21's own note
    does not spell out and which costs nothing: a mutation whose needle is a
    prefix silently rewrites a line's tail too, so the arm is not the mutation
    its author wrote.
    """
    at = text.find(needle)
    if at < 0:
        return True, ""          # occurrence count reports this separately
    end = at + len(needle)
    if end >= len(text) or text[end] == "\n":
        return True, ""
    rest = text[end:text.find("\n", end) if "\n" in text[end:] else len(text)]
    return False, rest


def needle_scan() -> list[str]:
    """Every arm whose `find` or `control_find` is unaimed.

    TWO CHECKS, not one:

      1. it occurs EXACTLY ONCE — not at least once. An arm whose needle occurs
         twice has two targets and hits neither (§16).
      2. it ENDS AT A LINE END (see `_ends_at_line_end`).
    """
    bad = []
    for arm in ARMS:
        text = (REPO / arm.path).read_text()
        for label, needle in (("find", arm.find),
                              ("control_find", arm.control_find)):
            n = text.count(needle)
            if n != 1:
                bad.append(f"{arm.name}: `{label}` occurs {n} times in "
                           f"{arm.path}, expected exactly 1")
                continue
            ok, rest = _ends_at_line_end(text, needle)
            if not ok:
                bad.append(f"{arm.name}: `{label}` is a PREFIX of a longer "
                           f"line in {arm.path} — the rest is {rest!r}. "
                           f"Appending a comment marker would comment it out.")
    return bad


def report_needle_scan() -> int:
    bad = needle_scan()
    if bad:
        print("NEEDLE SCAN FAILED — these arms are unaimed and cannot be "
              "killed:")
        for b in bad:
            print("  " + b)
        return 1
    print(f"needle scan: {len(ARMS)} arm(s), every `find` and `control_find` "
          f"occurs exactly once")
    return 0


def check_control_hashes() -> bool:
    if not CONTROL_HASHES.exists():
        print("NO CONTROL DIGESTS — run --record-control-hashes first.")
        return False
    # **PARSE THE FILE FIRST, THEN COMPARE OVER THE UNION.** Walking the
    # recorded file's lines alone made this check one-sided: a path in
    # `TOUCHED` that had never been recorded was simply never visited, so a
    # newly added subject — or a newly added suite, which is the half of
    # `TOUCHED` that grows most often — passed the gate silently until somebody
    # happened to re-record. `write_control_hashes` writes exactly `TOUCHED`,
    # so the union of "what is recorded" and "what this harness compares" is
    # the set over which BOTH directions of a disagreement are visible: a
    # subject with no digest, and a digest for something that is no longer a
    # subject. Either one means the file and the harness have drifted apart,
    # and neither may pass.
    recorded = {}
    for line in CONTROL_HASHES.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        want, rel = line.split(None, 1)
        recorded[rel.strip()] = want
    subjects = set(TOUCHED)
    ok = True
    for rel in sorted(set(recorded) | subjects):
        if rel not in recorded:
            print(f"CONTROL DIGEST ABSENT: {rel} is compared by this harness "
                  f"but has no recorded digest — run --needle-scan, review, "
                  f"then --record-control-hashes (§16)")
            ok = False
            continue
        if rel not in subjects:
            print(f"CONTROL DIGEST STALE: {rel} is recorded but not compared "
                  f"by this harness — re-run --record-control-hashes (§16)")
            ok = False
            continue
        want = recorded[rel]
        have = digest(rel)
        if have != want:
            print("CONTROL DIGEST MOVED — the tree is not at the control "
                  "bytes; nothing was mutated.")
            print(f"  {rel}\n      recorded {want[:8]}…   on disk {have[:8]}…")
            ok = False
    return ok


CONTROL_HEADER = """\
# Control digests for run-plat22-mutations.py.
#
# The bytes every arm restores to, and the bytes every arm's verdict was taken
# against. BOTH HALVES OF `TOUCHED` are here — the six mutation subjects AND
# the four suites the arms are graded by — which is Verification-Harness-Traps
# §16c's gap paid rather than inherited: a change that touches only a suite
# invalidates every arm graded against it while producing no overlap signal at
# all in a harness whose TOUCHED names subjects only.
#
# Recorded AFTER running the pre-commit hooks over every file (§16e). `shfmt`,
# `shellcheck`, `end-of-file-fixer`, `trim-trailing-whitespace`,
# `markdownlint-fix` and `cspell` all report Passed with the bytes unchanged,
# so the digests below are the digests the commit carries. Reading the files
# proves nothing here; running the hooks does.
#
# Refreshed with --record-control-hashes, which the needle scan GATES (§16):
# re-recording from a tree whose arms have stopped matching certifies the arms
# along with the bytes.
"""


def write_control_hashes():
    lines = [f"{digest(rel)}  {rel}" for rel in TOUCHED]
    CONTROL_HASHES.write_text(CONTROL_HEADER + "\n".join(lines) + "\n")
    print(f"recorded {len(lines)} control digest(s) to "
          f"{CONTROL_HASHES.relative_to(REPO)}")


def run_suite(suite: str) -> tuple[int, str]:
    NIMCACHE.mkdir(parents=True, exist_ok=True)
    stem = Path(suite).stem
    cmd = ["nim", "c", "-r", "--hints:off",
           f"--nimcache:{NIMCACHE}/{stem}",
           f"-o:{NIMCACHE}/{stem}.out"] + SUITE_CMD[suite] + [suite]
    p = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True,
                       timeout=2400, env=SUITE_ENV.get(suite))
    return p.returncode, p.stdout + p.stderr


def failure_lines_for(out: str, case: str) -> list[str]:
    """The `Check failed:` lines printed for `case`, in order.

    `unittest` prints the failure lines BEFORE the `[FAILED] <name>` line, so
    the block for a case is everything since the previous verdict line.
    """
    block: list[str] = []
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("[OK]") or s.startswith("[FAILED]"):
            name = s.split("] ", 1)[-1]
            if name == case:
                return block
            block = []
            continue
        block.append(s)
    return []


def verdict_for(out: str, case: str) -> str | None:
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("[OK] ") and s[5:] == case:
            return "OK"
        if s.startswith("[FAILED] ") and s[9:] == case:
            return "FAILED"
    return None


def apply_patch(rel: str, find: str, replace: str):
    path = REPO / rel
    text = path.read_text()
    assert text.count(find) == 1, f"needle not unique in {rel}"
    path.write_text(text.replace(find, replace, 1))


def restore(rel: str, original: str):
    (REPO / rel).write_text(original)


# ---------------------------------------------------------------------------
# the run
# ---------------------------------------------------------------------------

def load_because() -> dict:
    if BECAUSE_FILE.exists():
        return json.loads(BECAUSE_FILE.read_text())
    return {}


def derive(selected: list[Arm]) -> int:
    derived = {}
    for arm in selected:
        run_log_tag(arm)
        original = (REPO / arm.path).read_text()
        try:
            apply_patch(arm.path, arm.find, arm.replace)
            rc, out = run_suite(arm.suite)
        finally:
            restore(arm.path, original)
        lines = failure_lines_for(out, arm.kills)
        # `unittest` prefixes the line with the FILE AND POSITION, so the
        # marker is not at the start. Taking the substring from the marker is
        # also what makes the derived string position-independent: a line added
        # above the assertion would otherwise change every `because` in the
        # file (§17b's staleness, self-inflicted).
        checks = [l[l.index("Check failed:"):] for l in lines
                  if "Check failed:" in l]
        if not checks:
            print(f"{arm.name}: NO `Check failed:` line for '{arm.kills}' — "
                  f"cannot derive a `because`.")
            print("   verdict was:", verdict_for(out, arm.kills))
            continue
        # The FIRST one: the assertion the mutation reached first.
        text = re.sub(r"\s+", " ", checks[0]).strip()
        derived[arm.name] = text
        print(f"{arm.name}: because = {text}")
    # §17a's closing rule: two arms may not share a `because`.
    seen: dict[str, str] = {}
    clash = False
    for name, text in derived.items():
        if text in seen:
            print(f"REFUSED: {name} and {seen[text]} derived the same "
                  f"`because`; an arm must not be attributable to a case it "
                  f"did not break.")
            clash = True
        seen[text] = name
    if clash:
        return 2
    existing = load_because()
    existing.update(derived)
    BECAUSE_FILE.write_text(json.dumps(existing, indent=2, sort_keys=True)
                            + "\n")
    print(f"wrote {len(derived)} derived `because` string(s) to "
          f"{BECAUSE_FILE.relative_to(REPO)}")
    return 0


def grade(selected: list[Arm]) -> int:
    because = load_because()
    missing = [a.name for a in selected if a.name not in because]
    if missing:
        print(f"REFUSED: no derived `because` for {', '.join(missing)}. "
              f"Run --derive first; a typed one is a second copy of the code "
              f"(§17a).")
        return 2

    results = []
    for arm in selected:
        run_log_tag(arm)
        original = (REPO / arm.path).read_text()
        before = hashlib.sha256(original.encode()).hexdigest()

        # 1. the arm
        try:
            apply_patch(arm.path, arm.find, arm.replace)
            rc, out = run_suite(arm.suite)
        finally:
            restore(arm.path, original)
        after = hashlib.sha256((REPO / arm.path).read_bytes()).hexdigest()
        if after != before:
            results.append((arm, "HARNESS-FAILURE",
                            "the revert did not restore the bytes"))
            continue

        if "Error: " in out and "[OK]" not in out and "[FAILED]" not in out:
            results.append((arm, classify_unfinished_run(out), ""))
            continue

        v = verdict_for(out, arm.kills)
        if v is None:
            # §1a's mirror: a mutant that crashed the case prints no verdict
            # line for it, and a line parser folds that into SURVIVED.
            results.append((arm, "NO-VERDICT-FOR-KILLER",
                            "the run told you nothing"))
            continue
        if v == "OK":
            results.append((arm, "SURVIVED", ""))
            continue

        raw = failure_lines_for(out, arm.kills)
        lines = " ".join(l[l.index("Check failed:"):] if "Check failed:" in l
                         else l for l in raw)
        lines = re.sub(r"\s+", " ", lines)
        if because[arm.name] not in lines:
            results.append((arm, "MIS-ATTRIBUTED",
                            f"expected: {because[arm.name]}"))
            continue

        # 2. the behaviour-preserving control
        try:
            apply_patch(arm.path, arm.control_find, arm.control_replace)
            crc, cout = run_suite(arm.suite)
        finally:
            restore(arm.path, original)
        cafter = hashlib.sha256((REPO / arm.path).read_bytes()).hexdigest()
        if cafter != before:
            results.append((arm, "HARNESS-FAILURE",
                            "the control revert did not restore the bytes"))
            continue
        if verdict_for(cout, arm.kills) != "OK":
            results.append((arm, "CONTROL-HARNESS-FAILURE",
                            "the behaviour-preserving control reddened the "
                            "killer case"))
            continue

        results.append((arm, "KILLED", ""))

    print()
    print("| arm | subject | verdict | note |")
    print("|-----|---------|---------|------|")
    for arm, verdict, note in results:
        print(f"| {arm.name} | {Path(arm.path).name} | **{verdict}** | "
              f"{note} |")
    killed = sum(1 for _, v, _ in results if v == "KILLED")
    print()
    print(f"{killed} of {len(results)} KILLED")
    return 0 if killed == len(results) else 1


sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402
from harness_guard import run_log_tag, start_run_log  # noqa: E402
from harness_guard import classify_unfinished_run  # noqa: E402
from harness_guard import shim_suite_envs  # noqa: E402

# The suites that load isonim-gpui's shim IN THE TEST PROCESS, by the lane
# that owns each. They run with that lane's run library path
# (`test_lane_run_library_path`), and a shim that is not built is a refusal,
# not a run that could not start (`ci/lib/harness_guard.py`).
SHIM_SUITES = {SUITE_EDIT: "gpui-shell"}
SUITE_ENV = {}


def prepare_suite_env():
    envs, why = shim_suite_envs(SHIM_SUITES, root=REPO)
    if envs is None:
        print(f"REFUSING TO RUN: {why}")
        return False
    SUITE_ENV.update(envs)
    return True


def main() -> int:
    # AN UNDECLARED ARM ID, OR AN EMPTY `--only=`, IS REFUSED before anything
    # is touched (`ci/lib/harness_guard.py`).
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    # Every suite run of this grade is kept, so a failure carries its own
    # evidence (ci/lib/harness_guard.py).
    start_run_log(globals())
    ap = argparse.ArgumentParser()
    ap.add_argument("--needle-scan", action="store_true")
    ap.add_argument("--record-control-hashes", action="store_true")
    ap.add_argument("--derive", action="store_true")
    ap.add_argument("--only", default="")
    args = ap.parse_args()

    fh = take_lock()  # BEFORE any digest.

    if args.needle_scan:
        return report_needle_scan()

    if args.record_control_hashes:
        # §16: the scan GATES the recording. Recording first would certify a
        # tree in which an arm describes nothing.
        rc = report_needle_scan()
        if rc:
            return rc
        write_control_hashes()
        return 0

    rc = report_needle_scan()
    if rc:
        return rc
    if not check_control_hashes():
        return 3
    if not prepare_suite_env():
        return 2
    # PLAT-22 residue 13. AFTER the digest gate and BEFORE any mutation, so a
    # refusal here leaves the tree exactly as it was found.
    if not check_replay_server_runnable():
        return 3

    selected = ARMS
    if args.only:
        want = {s.strip() for s in args.only.split(",")}
        selected = [a for a in ARMS if a.name in want]
        if not selected:
            print(f"no arm matches {args.only}")
            return 2

    if args.derive:
        return derive(selected)
    return grade(selected)


if __name__ == "__main__":
    sys.exit(main())
