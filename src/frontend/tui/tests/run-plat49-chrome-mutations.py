#!/usr/bin/env python3
"""PLAT-49 parts A and B — the mutation harness for the user's 2026-10-01 findings on
the terminal and GPUI front-ends' chrome: one root menu button with cascading
submenus (finding 1), a drag only from a tab moved past a threshold (2), no
title row inside a pane (3), tab strips on their own ground with a selected
tab of its own background and foreground (4), the debugger controls' tooltip
from `debug_controls_vm` (5), the omnibar's placeholder and caret from the
Omnibar ViewModel and a DECSCUSR caret in the terminal (6), no key hints on
the status line (10), variable rows tagged with their category instead of
separator rows (12), and dividers on the panes' own ground (13) — and, part B,
session tabs as separate items with the spec's agent state (7), the call trace
as the desktop's semantic rows (8), the footer's auto-hide labels in the status
row with the desktop's hover and click (9), GoldenLayout's drop zones (11), the
event log's columns (14), and a click that echoes nothing — and the review's
(2026-10-03): the status row in the desktop's order (file info, then labels),
GoldenLayout's ground bands splitting the whole layout, the current call on
its own ground, the session strip's "+" opening a second recording in its own
tab (terminal and GPUI), and the desktop event log's column menu.

    python3 src/frontend/tui/tests/run-plat49-chrome-mutations.py
    python3 ... --needle-scan
    python3 ... --record-control-hashes
    python3 ... --only=MN1,TC2

Run from the repository root, inside the dev shell, with `REPLAY_SERVER_BIN`
exported (the real-PTY suite and the GPUI plan suite open the real `calc`
recording and step it). The GPUI suites load `libgpui_nim_shim`; the harness
puts `$ISONIM_GPUI_SHIM_DIR` (else `../isonim-gpui/rust/target/debug`) on
`LD_LIBRARY_PATH`. CR1's subject is in the SIBLING `isonim-tui`
(`$ISONIM_TUI_SRC`, else `../isonim-tui/src`) — the terminal binary links it.
DT1 runs the REAL Electron app (`scripts/plat49-capture-electron.sh`, which
compiles this checkout's desktop JavaScript into a prefix); it needs Xvfb
(started when no display is set) and the built frontend `just build-once`
leaves.

ONE ARM PER CLAIM, each naming the case (or the gate) that must die:

  | finding | arms |
  |---|---|
  | 1 menu: one root button, cascades | MN1 (terminal submenu under, not beside), MN2 (terminal submenu not level with its folder), MN3 (terminal Right does not enter), GM1 (GPUI submenu not beside), GM2 (GPUI Right does not enter) |
  | 2 a click is a click | DG1 (no threshold), DG2 (a press picks the tab up), DG3 (a click's report on the status line), DG4 (a divider click resizes) |
  | 3 no title rows | TI1 (the call trace's heading under the strip), TI2 (no strip over a pane), TI3 (GPUI keeps the heading), TI4 (GPUI's bare pane without a strip), TI5 (GPUI's State view titles itself) |
  | 3 a lone editor's tab is its file | ET1 (the terminal's tab names the pane), ET2 (the dirty mark dropped from the shared label), ET3 (GPUI's tab names the pane), ET4 (GPUI's tab never follows the buffer) |
  | 4 tab strips | TC1 (the strip on the body's ground), TC2 (the selected tab on the strip's ground), TC3 (the selected tab in the inactive ink), TC4 (monochrome without reverse), TC5 (GPUI's selected tab without its background), TC6 (GPUI's strip without its ground) |
  | 5 tooltips | TT1 (the key dropped from the tooltip), TT2 (the label table off by one), TT3 (the terminal draws no label), TT4 (GPUI's popover not the ViewModel's) |
  | 6 omnibar | OB1 (another placeholder), OB2 (overwrite inserts), OB3 (the caret does not move), OB4 (the terminal's caret always a block), OB5 (the field on the bar's ground), OB6 (no drawn caret where shapes are unknown), OB7 (GPUI's caret glyphs swapped), CR1 (isonim-tui: the Linux console told it has shapes), DT1 (the desktop's palette words of its own) |
  | 10 key hints | KH1 (a hint strip back on the status line) |
  | 12 variables | VR1 (no tag), VR2 (the wrong category colour), VR3 (two categories one letter), VR4 (separator rows back) |
  | 13 dividers | DV1 (dividers on the canvas), DV2 (dividers in the text ink) |
  | B 8 call trace | CT1 (return dropped), CT2 (argument names dropped), CT3 (the native decoder drops arguments), CT4 (None returns shown), CT5 (terminal arguments in body text), CT6 (current call not selected), CT7 (toggle press off by one), CT8 (row click goes nowhere), CT9 (toggle command swapped), CT10 (GPUI arguments in body text), CT11 (GPUI row press goes nowhere), CT12 (GPUI selects no call), CT13 (current call one level too deep), CT14 (the desktop drops returns) |
  | B 14 event log | EL1 (location shown by default), EL2 (a move puts it last), EL3 (the last column hidden), EL4 (no header), EL5 (rows draw hidden columns), EL6 (`:column-show` changes nothing), EL7 (GPUI draws hidden columns), EL8 (the desktop shows location), EL9 (the columns lost at the next stop), EL10 (the omnibar has no column commands), EL11 (the terminal's command does nothing), EL12 (GPUI's command does nothing) |
  | B 11 drop zones | DZ1 (an eighth, not a quarter), DZ2 (no centre: GoldenLayout's halves), DZ3 (right half before), DZ4 (terminal transposed), DZ5 (terminal right half before), DZ6 (lone strip splits), DZ7 (a click activates the neighbour), DZ8 (GPUI transposed), DZ9 (GPUI right half before) |
  | B 9 footer | FT1 (labels above the status line), FT2 (status text under the labels), FT3 (a click reveals), FT4 (the open pane over the arrangement), FT5 (two open), FT7 (no preview delay), FT8 (no leave grace), FT9 (terminal hover not wired), FT10 (terminal clock not run), FT11 (GPUI click never docks), FT12 (GPUI area under the footer), FT13 (GPUI hover not wired), FT14 (GPUI open pane over the arrangement) |
  | B 7 session tabs | ST1 (no progress), ST2 (tooltip without progress), ST3 (a lone tab closable), ST4 (no gap), ST5 (inactive on the raised ground), ST6 (× activates), ST7 (no tab tooltip), ST8 (GPUI no gap), ST9 (GPUI no agent indicator) |
  | B leftover | LO1 (a tab click echoes its command) |
  | review: footer order | FO1 (no file info drawn), FO2 (labels over the file info), FO3 (the hit-test ignores the file info), FO4 (GPUI's labels over its file info), FO5 (no language named) |
  | review: ground bands | RB1 (half GoldenLayout's band), RB2 (no terminal band), RB3 (a header loses to the band), RB4 (a same-axis root wrapped), RB5 (a whole share, not half), RB6 (no GPUI band), RB7 (right band puts it left), RB8 (the wrapped root keeps three shares), RB9 (the terminal's band three times too deep) |
  | review: current call ground | CG1 (on the pane's ground), CG2 (the active-row ground is the panel's), CG3 (GPUI's muted toggle on the ground) |
  | review: the strip's + | NT1 (terminal no +), NT2 (+ opens the plain omnibar), NT3 (the choice never reaches the host), NT4 (a typed path not offered), NT5 (a tab click does not switch the panes), NT6 (a closed tab's engine keeps running), NT7 (GPUI's tab click does not switch the window), NT8 (GPUI no +), NT9 (no recording listed), NT10 (GPUI's leaves keep the first session's ViewModels) |
  | review: desktop column menu | EM1 (the menu changes the ViewModel, not the table) |

THREE VERDICTS (Verification-Harness-Traps §1): `killed` (the named case
reported [FAILED], or the named gate failed), `SURVIVED` (the case [OK] / the
gate green), `HARNESS-FAILURE` (the needle was not unique, the suite did not
compile, the mutated binary did not build, or the run printed no result
lines). A run that prints nothing is never a kill.

Every Nim suite is run FILTERED to its killer case (std/unittest's own name
argument), so an arm costs one case rather than a suite; the control run is
unfiltered and must name every killer as [OK].

THE BINARY IS PART OF THE SUBJECT: an arm graded by the real-PTY suite
rebuilds `build/bin/codetracer-tui` with the defect (`just build-tui`), one
graded by the GPUI plan suite rebuilds `build/bin/codetracer-gpui`
(`just build-gpui`), and both again from the restored tree afterwards.

RESTORATION is from an in-memory snapshot, and every touched file's SHA-256
is compared with the pre-run baseline after each arm (§32). The full run
refuses unless the needle scan is clean AND every touched file matches
`plat49-chrome-mutation-control.sha256`. The sibling subject is recorded under
`isonim-tui/src/...`, relative to its source root, so the control reads the
same on every checkout.

NO DECLARED SURVIVORS.

No mocks: every suite graded here runs the product's own ViewModels, the
product's own runtime and shell, a real PTY with the real `calc` recording,
the shipped GPUI binary's window plan, and the real Electron app.
"""

from __future__ import annotations

import hashlib
import os
import re
import signal
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]            # .../codetracer

# --- subjects ---------------------------------------------------------------
TOPBAR = "src/frontend/tui/app/views/top_bar.nim"
SHELL = "src/frontend/tui/app/views/shell.nim"
BINDING = "src/frontend/tui/app/layout/binding.nim"
RUNTIME = "src/frontend/tui/app/runtime.nim"
ROLES = "src/frontend/tui/app/theme/roles.nim"
STATUS = "src/frontend/tui/app/views/status_bar.nim"
VARS = "src/frontend/tui/app/views/variables.nim"
TUIMAIN = "src/frontend/tui/main.nim"
DCVM = "src/frontend/viewmodel/viewmodels/debug_controls_vm.nim"
OMNIVM = "src/frontend/viewmodel/viewmodels/omnibar_vm.nim"
STATEVM = "src/frontend/viewmodel/viewmodels/state_vm.nim"
DESKPALETTE = "src/frontend/viewmodel/views/isonim_command_palette_view.nim"
WINTOP = "src/frontend/gpui/window_top_bar.nim"
WINGEOM = "src/frontend/gpui/window_geometry.nim"
CHROME = "src/frontend/gpui/chrome.nim"
GPUIMAIN = "src/frontend/gpui/main.nim"
PRODMODE = "src/frontend/viewmodel/viewmodels/product_mode.nim"
PANEVIEWS = "src/frontend/view_vocabulary/pane_views.nim"
# PLAT-49 part B's subjects.
CALLVM = "src/frontend/viewmodel/viewmodels/calltrace_vm.nim"
EVLOGVM = "src/frontend/viewmodel/viewmodels/event_log_vm.nim"
STORE = "src/frontend/viewmodel/store/replay_data_store.nim"
INTERACT = "libs/ct-docking-layout/src/ct_docking_layout/layout_interaction.nim"
GLHIT = "libs/ct-docking-layout/src/ct_docking_layout/golden_layout_hit.nim"
LAYMODEL = "libs/ct-docking-layout/src/ct_docking_layout/layout_model.nim"
HOVER = "libs/ct-docking-layout/src/ct_docking_layout/auto_hide_hover.nim"
SESSTABS = "src/frontend/headless_app/session_tabs.nim"
CALLVIEW = "src/frontend/tui/app/views/call_trace.nim"
EVLOGVIEW = "src/frontend/tui/app/views/event_log.nim"
TUISESSION = "src/frontend/tui/host/tui_session.nim"
# The native hosts' shared driver (`ad7805dbd`): what follows a call-trace
# click or toggle, for the terminal and GPUI alike.
SESSDRIVER = "src/frontend/host/session_driver.nim"
NATIVEHOST = "src/frontend/host/native_host.nim"
GPUILEAVES = "src/frontend/gpui/app/leaves.nim"
# `window_gestures.nim` left the subjects 2026-11-14: since `24a718a9f2` a
# label click is a press of the label (`layout.toggle-docked-pane`, decided in
# `gpui/main.nim` from the committed layout), and the direction the gesture
# computes no longer decides anything (FT11, re-aimed below, SURVIVED there).
# `ui/event_log.nim` and `ui/calltrace.nim` are no longer subjects: the
# desktop draws both panes through the ONE generic view each
# (`1c18341dd`, `730399e0e`) and decodes the call trace with the shared
# store, so EL8, EM1 and CT14 aim there (re-aimed 2026-10-23).
OMNISRC = "src/frontend/viewmodel/viewmodels/omnibar_sources.nim"
# The review's subjects (2026-10-03): the footer's file info, the session
# strip's "+" and the hosts that open a second session, the desktop's column
# menu.
FOOTERINFO = "src/frontend/headless_app/footer_info.nim"
TUIAPP = "src/frontend/tui/app/tui_app.nim"
DESKEVLOGVIEW = "src/frontend/viewmodel/views/isonim_event_log_view.nim"
GPUISHELL = "src/frontend/gpui/app/shell.nim"
ISONIM_TUI_SRC_DIR = Path(os.environ.get(
    "ISONIM_TUI_SRC", str(ROOT.parent / "isonim-tui" / "src")))
CARET = str(ISONIM_TUI_SRC_DIR / "isonim_tui" / "caret.nim")

# --- suites and gates ---------------------------------------------------------
VMU = "src/frontend/viewmodel/tests/unit/test_plat49_chrome_models.nim"
T1 = "src/frontend/tui/tests/test_plat49_chrome_shell.nim"
REF = "src/frontend/tui/tests/test_plat49_desktop_reference.nim"
PROF = "src/frontend/tui/app/tests/test_layout_profiles.nim"
PTY = "src/frontend/tui/tests/real_terminal/test_plat49_chrome.nim"
GPLAN = "src/frontend/gpui/tests/test_plat49_gpui_plan.nim"
DESKTOP_GATE = "scripts/plat49-capture-electron.sh"
# PLAT-49 part B's suites, and the desktop gate filtered to part B's spec (a
# `#<grep>` suffix names the filter; the script itself is the one gate file).
VMU2 = "src/frontend/viewmodel/tests/unit/test_plat49_panes_models.nim"
T2 = "src/frontend/tui/tests/test_plat49_panes_shell.nim"
REF2 = "src/frontend/tui/tests/test_plat49_panes_reference.nim"
PTY2 = "src/frontend/tui/tests/real_terminal/test_plat49_panes.nim"
GPLAN2 = "src/frontend/gpui/tests/test_plat49_panes_gpui_plan.nim"
GPLAN54 = "src/frontend/gpui/tests/test_plat54_gpui_agent_activity.nim"
  # PLAT-54's window suite: a live agent session's tab, read off the window's
  # render plan, carries one progress pie (ST9's killer).
DESKTOP_GATE_B = DESKTOP_GATE + "#panes"
SPEC_B = "src/tests/gui/tests/visual/plat49-panes-capture.spec.ts"

# PANEVIEWS LEFT THE SUBJECTS 2026-10-17: its two arms (TI5, EL7) graded
# what the GPUI window drew through the vocabulary's State and Event Log
# views, and the Electron-parity redesign draws both panes natively
# (`leaves.renderState`, `leaves.renderEventLog`), so both arms SURVIVED as
# no-ops and were re-aimed at those procs. No arm of this harness aims at
# `pane_views.nim` any more, and a subject with no arm is refused.
SUBJECTS = [TOPBAR, SHELL, BINDING, RUNTIME, ROLES, STATUS, VARS, TUIMAIN,
            DCVM, OMNIVM, STATEVM, DESKPALETTE, WINTOP, WINGEOM, CHROME,
            GPUIMAIN, PRODMODE, CARET,
            CALLVM, EVLOGVM, STORE, INTERACT, LAYMODEL, HOVER, SESSTABS,
            CALLVIEW, EVLOGVIEW, TUISESSION, NATIVEHOST, GPUILEAVES,
            SESSDRIVER, OMNISRC,
            FOOTERINFO, TUIAPP, DESKEVLOGVIEW, GPUISHELL, GLHIT]
SUITES = [VMU, T1, REF, PROF, PTY, GPLAN, DESKTOP_GATE,
          VMU2, T2, REF2, PTY2, GPLAN2, DESKTOP_GATE_B]


def suite_file(path: str) -> str:
    """The file a suite key names (a gate's `#<grep>` suffix dropped)."""
    return path.split("#", 1)[0]


TOUCHED = list(dict.fromkeys(SUBJECTS + [suite_file(p) for p in SUITES] +
                             [SPEC_B]))

# How each suite is run: (backend, lane whose `--path`s it needs).
SUITE_KIND = {
    VMU: ("c", "vm-unit"),
    T1: ("c", "tui"),
    REF: ("c", "tui"),
    PROF: ("c", "tui"),
    PTY: ("c", "tui-real-terminal"),
    GPLAN: ("c", "gpui-shell"),
    # The real desktop, filtered to its one case (a regex without spaces:
    # `just` word-splits the arguments it forwards to Playwright).
    DESKTOP_GATE: ("electron", "root.menu"),
    VMU2: ("c", "vm-unit"),
    T2: ("c", "tui"),
    REF2: ("c", "tui"),
    PTY2: ("c", "tui-real-terminal"),
    GPLAN2: ("c", "gpui-shell"),
    DESKTOP_GATE_B: ("electron", "panes.and.session"),
}
BINARY_SUITES = {PTY, PTY2}
  # graded against a REBUILT codetracer-tui
GPUI_BINARY_SUITES = {GPLAN, GPLAN2, GPLAN54}
  # read the WINDOW's render plan of a REBUILT codetracer-gpui
UNISOLATED_SUITES: set = set()

CONTROL_HASHES = HERE / "plat49-chrome-mutation-control.sha256"
ANSWER_FILES = [ROOT / "src/tests/visual/answers" / n for n in
                ("plat49-chrome.electron.json", "plat49-panes.electron.json")]
  # what the desktop gates write; restored after every run (`run_electron`)
SUITE_TIMEOUT = int(os.environ.get("CT_P49_SUITE_TIMEOUT", "3600"))
# The desktop gate's own bound. Its capture script first builds this
# checkout's desktop prefix with `repro build`, and with repro 0.2.27 that one
# build takes 60-90 minutes on the x86_64-linux workstation (serial producer
# interface extraction, reprobuild-pm issues 6afc8f22). Under SUITE_TIMEOUT
# the gate was killed inside the build every time and graded nothing.
ELECTRON_TIMEOUT = int(os.environ.get("CT_P49_ELECTRON_TIMEOUT", "9000"))
SHIM = Path(os.environ.get("ISONIM_GPUI_SHIM_DIR",
                           str(ROOT.parent / "isonim-gpui/rust/target/debug")))
RESULT_LINE = re.compile(r"^\s*(?:\x1b\[[0-9;]*m)*\[(OK|FAILED)\]\s*"
                         r"(?:\x1b\[[0-9;]*m)*\s*(.*?)\s*$")

# --- the killer cases, spelled once ------------------------------------------
V_TOOLTIP = "label and key, or the bare label; one table of labels"
V_PLACEHOLDER = "one placeholder, the desktop palette's words"
V_CARET = "insert at the caret; Left / Right / Home / End; Backspace and Delete"
V_OVERWRITE = ("overwrite replaces the character under the caret; at the end "
               "it appends")
V_CATEGORY = "six categories, six distinct one-letter tags"
S_CLICK = ("a click activates, a small move is still a click, past the "
           "threshold is a drag")
S_DIVIDER = "a divider released within the threshold resizes nothing"
S_STRIPS = "every pane's first row is a strip; no painter heading shows"
S_DIVSURFACE = "every divider cell sits on the panes' own surface"
S_TOOLTIP = "a hovered control's tooltip is drawn under it"
S_FIELD = ("the field shows the ViewModel's placeholder; open, the caret is at "
           "the ViewModel's cursor")
S_VARS = ("no scope rows; each row's first cell is its category tag in its "
          "colour")
R_TERMMENU = ("the terminal draws the same menu: one button, a first level "
              "below it, a cascade")
R_GPUIMENU = ("GPUI draws the same menu: one button, a first level below it, "
              "a cascade")
R_TOOLTIPS = ("every transport tooltip is the ViewModel's, over the desktop's "
              "binding")
H_NOHINTS = "the status bar carries no key-hint strip, at any profile or mode"
P_MENU = ("row 0 holds one root button; Alt+` drops the first level; Right "
          "cascades")
P_CLICKS = ("clicks never drag; a tab click activates; past the threshold is a "
            "drag")
P_STRIPS = ("no title rows; strips on their own ground; the selected tab its "
            "own bg and fg; dividers on the panes' ground")
P_MONO = ("monochrome: the selected tab is reverse + bold and the only "
          "reversed tab")
P_OMNIBAR = ("placeholder from the ViewModel on its own ground; the caret is "
             "the terminal's cursor")
P_DRAWN = "a terminal without cursor shapes gets the caret drawn into its cell"
P_VARS = ("no category rows, no lone first column: each row starts with its "
          "tag")
G_MENU = ("one root menu button; the first level below it; submenus cascade "
          "right")
G_HEADINGS = "no heading in any pane; every pane box has a strip naming it"
# RENAMED 2026-10-17 with the Electron-parity redesign: the desktop's strip
# is transparent over the window's ground, the selected tab on its pane's.
G_STRIPS = ("strips on the window's ground; the selected tab one shape with its "
            "pane")
G_EDITORTAB = "a lone editor's tab is its file; an Edit window's marks it dirty"
G_TOOLTIP = "the pointer over a control: the ViewModel's tooltip"
G_OMNIBAR = "the omnibar: the ViewModel's placeholder; the query with its caret"
D_DESKTOP = "gate:" + DESKTOP_GATE
# PLAT-49 part B.
V2_ROW = "callee, arguments with values, return value, toggle, flags"
V2_PARTS = "the parts in the desktop's order, each of its kind"
V2_WIRE = "the wire's arguments and return values decode to the row's parts"
V2_COLDEF = "the desktop's set, its order, location hidden by default"
V2_COLHIDE = "show, hide, and the last visible column stays"
V2_COLMOVE = "reorder along the visible order; hidden columns keep their places"
V2_ZONES = "a quarter on each side, the SMALLER centre joins (PLAT-51)"
V2_HALVES = "a tab's left half inserts before it, its right half after it"
V2_OPEN = "open, one at a time, close; never persisted"
V2_HOVER = "a preview after the delay; leaving closes it after the grace"
V2_AGENT = ("an agent working in the session: its progress in the tooltip, "
            "not the tab's words")
S2_PIE = "one pie per agent tab, in its ground's ink at 3.3:1, no n/m on the tab"
S2_SWEEP = "the hit-test answers GoldenLayout's quarters, cell by cell"
S2_HALVES = ("a tab's halves insert before and after it; a click is still "
             "that tab's")
S2_LONE = "a lone pane's strip is its header: a drop there joins it"
S2_FOOTER = ("on the status row, left of the status text; the body keeps its "
             "rows")
S2_DOCK = "a click on a label docks its pane open in a band; a second closes it"
S2_ROLES = "each part in its role; the current call selected"
S2_HIT = "a press on a row is a jump, on its toggle an expand or collapse"
S2_LOGHEAD = "a header of the visible columns, location hidden by default"
S2_TABS = "each tab its own ground, a bar cell between two, the close control"
S2_TABTIP = ("a hovered tab's tooltip — the agent's task and progress — under "
             "it")
S2_REALTABS = "the tabs of a real application: label, close, agent from its store"
R2_ROWS = "every desktop call-trace row is the ViewModel's row of that call"
P2_JUMP = "a click on a row goes to that call; a toggle collapses and expands"
P2_ROWSCUR = ("the rows carry arguments, returns and toggles; the current call "
              "selected")
P2_LOG = "a header of tick, #, kind, output; location only when shown"
P2_HOVER = "the labels are on the status row; a hover previews after a moment"
P2_CLICKS = "a tab click activates it and writes no layout command"
G2_ROWS = ("each row is its parts, in the desktop's colours; the current call "
           "selected")
G2_JUMP = "a press on a row goes there; a press on its toggle collapses it"
G2_LOG = "the table's columns are the ViewModel's: tick, #, kind, output"
G2_FOOTER = "the labels are in the footer, the window's status bar"
G2_HOVER = "a hover previews after the delay; leaving closes it after the grace"
G2_DOCK = ("a click docks the pane open — a band the tree gives up — and a "
           "second closes it")
G2_ZONES = "a quarter on each side, the SMALLER centre joins; a tab's halves"
G2_TABS = ("each tab its own box with a gap, the close control, the agent's "
           "progress")
V2_LOGCMD = "the omnibar's column commands: show / hide and move, every column"
S2_LOGCMD = "the omnibar's column commands change the pane's columns"
G2_LOGCMD = "the omnibar's column command shows the location column"
D_DESKTOP_B = "gate:" + DESKTOP_GATE_B
# The review's (2026-10-03).
V3_BAND = "the band is GoldenLayout's 50 px, in any front-end's unit"
V3_WRAP = "the root is wrapped half and half when it runs the other way"
V3_JOIN = "the root joins at that end when it already runs that way"
V3_ROOTDROP = "a docked pane drops onto the band too; a drop target, a command"
V3_OPEN = "`:open ` is the recording mode; a typed path is offered first"
V3_INFO = "the language and the encoding, as the desktop's"
S3_ORDER = "the file info, then the labels, then the status text"
S3_EDGE = "along the layout's outer edge a drop splits the WHOLE layout"
S3_ADD = "the + after the tabs — with one session too — and its tooltip"
S3_ADDRUN = "a press on it opens the omnibar on `:open `; the choice goes to the host"
P3_EDGE = "a drag to the layout's right edge splits the whole layout there"
P3_ADD = "a recording opened in a new tab, switched to and back, closed"
G3_ADD = ("the + with one session; a recording chosen opens beside it; a "
          "tab switches; a close stops it")
G4_AGENTPIE = "a live session: rows arrive over ACP, the tab and the pane agree"

CASE_SUITE = {
    G4_AGENTPIE: GPLAN54,
    V_TOOLTIP: VMU, V_PLACEHOLDER: VMU, V_CARET: VMU, V_OVERWRITE: VMU,
    V_CATEGORY: VMU,
    S_CLICK: T1, S_DIVIDER: T1, S_STRIPS: T1, S_DIVSURFACE: T1,
    S_TOOLTIP: T1, S_FIELD: T1, S_VARS: T1,
    R_TERMMENU: REF, R_GPUIMENU: REF, R_TOOLTIPS: REF,
    H_NOHINTS: PROF,
    P_MENU: PTY, P_CLICKS: PTY, P_STRIPS: PTY, P_MONO: PTY, P_OMNIBAR: PTY,
    P_DRAWN: PTY, P_VARS: PTY,
    G_MENU: GPLAN, G_HEADINGS: GPLAN, G_STRIPS: GPLAN, G_TOOLTIP: GPLAN,
    G_EDITORTAB: GPLAN,
    G_OMNIBAR: GPLAN,
    D_DESKTOP: DESKTOP_GATE,
    V2_ROW: VMU2, V2_PARTS: VMU2, V2_WIRE: VMU2, V2_COLDEF: VMU2,
    V2_COLHIDE: VMU2, V2_COLMOVE: VMU2, V2_ZONES: VMU2, V2_HALVES: VMU2,
    V2_OPEN: VMU2, V2_HOVER: VMU2, V2_AGENT: VMU2,
    S2_SWEEP: T2, S2_HALVES: T2, S2_LONE: T2, S2_FOOTER: T2, S2_DOCK: T2,
    S2_ROLES: T2, S2_HIT: T2, S2_LOGHEAD: T2, S2_TABS: T2, S2_TABTIP: T2,
    S2_REALTABS: T2, S2_PIE: T2,
    R2_ROWS: REF2,
    P2_JUMP: PTY2, P2_LOG: PTY2, P2_HOVER: PTY2, P2_CLICKS: PTY2,
    G2_ROWS: GPLAN2, G2_JUMP: GPLAN2, G2_LOG: GPLAN2, G2_FOOTER: GPLAN2,
    G2_HOVER: GPLAN2, G2_DOCK: GPLAN2, G2_ZONES: GPLAN2, G2_TABS: GPLAN2,
    V2_LOGCMD: VMU2, S2_LOGCMD: T2, G2_LOGCMD: GPLAN2,
    D_DESKTOP_B: DESKTOP_GATE_B,
    V3_BAND: VMU2, V3_WRAP: VMU2, V3_JOIN: VMU2, V3_ROOTDROP: VMU2,
    V3_OPEN: VMU2, V3_INFO: VMU2,
    S3_ORDER: T2, S3_EDGE: T2, S3_ADD: T2, S3_ADDRUN: T2,
    P3_EDGE: PTY2, P3_ADD: PTY2, P2_ROWSCUR: PTY2,
    G3_ADD: GPLAN2,
}
NAMED_CASES = list(CASE_SUITE)


@dataclass
class Arm:
    id: str
    path: str
    find: str
    replace: str
    killer: str
    why: str
    also: tuple = ()

    def edits(self):
        return [(self.path, self.find, self.replace), *self.also]


ARMS = [
    # --- 1. the menu: one root button, cascading submenus --------------------
    Arm("MN1", TOPBAR,
        "          row = dr.row - f\n      col = c + w\n",
        "          row = dr.row - f\n      col = c\n",
        R_TERMMENU,
        "the terminal's submenu opens over its parent, not beside it"),
    Arm("MN2", TOPBAR,
        "        if dr.item >= 0 and lv.items[dr.item].index == entered:\n          row = dr.row - f\n",
        "        if dr.item >= 0 and lv.items[dr.item].index == entered:\n          row = 1\n",
        R_TERMMENU,
        "the terminal's submenu starts at the top, not level with its folder"),
    # MN3 RE-AIMED 2026-11-09: `e91f95ce8` routes Right to the named
    # operation `menu.enter-folder`; the defect is unchanged.
    Arm("MN3", RUNTIME,
        '  programMenu.bindOp("menu.enter-folder", act do:\n'
        '    discard rt.app.menu.enterFolder())\n',
        '  programMenu.bindOp("menu.enter-folder", act do:\n'
        '    rt.app.menu.moveHighlight(1))\n',
        P_MENU,
        "Right on a folder moves the highlight instead of opening the submenu"),
    Arm("GM1", WINTOP,
        "          y = r.rect.y - 4\n      x = px + w\n",
        "          y = r.rect.y - 4\n      x = px\n",
        R_GPUIMENU,
        "GPUI's submenu popover opens over its parent"),
    # GM2 RE-AIMED 2026-11-09: `e91f95ce8` routes GPUI's Right to the named
    # operation `menu.enter-folder`; the defect is unchanged.
    Arm("GM2", GPUIMAIN,
        '  programMenu.bindOp("menu.enter-folder", act do:\n'
        '    discard gMenu.enterFolder()\n',
        '  programMenu.bindOp("menu.enter-folder", act do:\n'
        '    gMenu.moveHighlight(1)\n',
        G_MENU,
        "GPUI's Right key moves the highlight instead of opening the submenu"),

    # --- 2. a click is a click -------------------------------------------------
    Arm("DG1", BINDING,
        "    (abs(col - b.pressCol) >= DragThresholdCols or\n",
        "    (abs(col - b.pressCol) >= 0 or\n",
        S_CLICK,
        "no drag threshold: any press is past it"),
    # Re-aimed at the rewritten site (codetracer 14cff691a: a press marks
    # the pick through `markPick`): the same "pick up at once" defect.
    Arm("DG2", BINDING,
        '        b.markPick(builtinRef(tab.get))\n        return action(lasNoGesture, "pressed the " & $tab.get & " tab")\n',
        '        return b.beginDrag(tab.get)\n',
        S_CLICK,
        "a press on a tab picks it up at once (the old behaviour)"),
    Arm("DG3", RUNTIME,
        "  if acted.status in MouseNoteStatuses or\n     (inGesture and acted.status != lasNoGesture):\n    rt.note(acted.message)\n",
        "  if true:\n    rt.note(acted.message)\n",
        P_CLICKS,
        "every layout report, a plain click's included, goes to the status line"),
    Arm("DG4", BINDING,
        "      if not past:\n        # A click on the divider (within the threshold) is what it was\n",
        "      if false:\n        # A click on the divider (within the threshold) is what it was\n",
        S_DIVIDER,
        "a divider released one cell over resizes the split"),

    # --- 3. no title rows ------------------------------------------------------
    Arm("TI1", SHELL,
        "      discard paintCallTrace(g, under, model.callTrace)\n",
        "      discard paintCallTrace(g, content, model.callTrace)\n",
        P_STRIPS,
        "the call trace's own heading shows under its strip"),
    Arm("TI2", SHELL,
        "  paintTabRow(g, a.row, a.col, stripTabs, stripActive, inner,\n",
        "  discard stripTabs\n  if false: paintTabRow(g, a.row, a.col, stripTabs, stripActive, inner,\n",
        S_STRIPS,
        "no strip is painted over a pane: the painters' headings show"),
    Arm("TI3", GPUIMAIN,
        "      markPaneScope(r, pane, id)\n    stripHeading(r, pane)\n",
        "      markPaneScope(r, pane, id)\n",
        G_HEADINGS,
        "the GPUI window keeps every leaf's heading"),
    Arm("TI4", WINGEOM,
        "    if tabs.len >= 1:\n      node.strip = PxRect(",
        "    if tabs.len > 1:\n      node.strip = PxRect(",
        G_HEADINGS,
        "a bare pane in the GPUI window has no strip naming it"),

    # TI5 RE-AIMED 2026-10-17: the redesigned GPUI State pane is drawn
    # natively by `leaves.renderState` (the desktop's head, code line and
    # rows); the vocabulary's collapsible root it used to title no longer
    # reaches the window, so the old mutation SURVIVED as a no-op. The same
    # defect, planted where the pane is drawn now: a "State" row at its top.
    Arm("TI5", GPUILEAVES,
        '  r.setAttribute(body, "data-ct-state", "desktop")\n',
        '  r.setAttribute(body, "data-ct-state", "desktop")\n'
        '  r.appendChild(body, r.createTextNode("State"))\n',
        G_HEADINGS,
        "GPUI's State pane titles itself again under its strip"),

    # --- 3. a lone editor's tab is its file ----------------------------------
    # ET1 RE-AIMED 2026-12-28: 8975581ba nested the assignment one level deeper.
    Arm("ET1", SHELL,
        "      if file.len > 0:\n        lone = file\n",
        "      if false:\n        lone = file\n",
        P_STRIPS,
        "the terminal's lone editor tab names the pane, not its file"),
    # ET2 RE-AIMED 2026-10-17: the label is the file's folder and name now
    # (`calc/main.py`, the desktop's), so the dirty mark closes a two-line
    # expression; the defect still drops it.
    Arm("ET2", PRODMODE,
        '  (if folder.len > 0: folder & "/" & name else: name) &\n'
        '    (if dirty: " ●" else: "")\n',
        '  (if folder.len > 0: folder & "/" & name else: name) &\n'
        '    ""\n',
        G_EDITORTAB,
        "the shared editor tab label drops the unsaved-changes mark"),
    Arm("ET3", GPUIMAIN,
        "                           @[($paneEditor, gEditorTab)],\n",
        "                           @[],\n",
        G_EDITORTAB,
        "GPUI's lone editor tab names the pane, not its file"),
    Arm("ET4", GPUIMAIN,
        "  gEditorTab = label\n  if windowDrawn():\n",
        "  gEditorTab = label\n  if false:\n",
        G_EDITORTAB,
        "GPUI's editor tab is not redrawn when the buffer turns dirty"),

    # --- 4. tab strips ---------------------------------------------------------
    Arm("TC1", ROLES,
        "    srTabBar: fgbg(dgTab, dtColorsUiTextPrimaryDisabled,\n                   dtColorsUiSurfacePrimaryDefault, baseSurface = true),\n",
        "    srTabBar: fgbg(dgTab, dtColorsUiTextPrimaryDisabled,\n                   dtColorsUiSurfaceBasePanel, baseSurface = true),\n",
        P_STRIPS,
        "the tab strip on the pane body's ground"),
    Arm("TC2", ROLES,
        "    srTabActive: fgbg(dgTab, dtColorsUiTextPrimaryHeadings,\n                      dtColorsUiSurfacePrimaryTertiary,",
        "    srTabActive: fgbg(dgTab, dtColorsUiTextPrimaryHeadings,\n                      dtColorsUiSurfaceBaseRaised,",
        P_STRIPS,
        "the selected tab on the strip's own ground"),
    Arm("TC3", ROLES,
        "    srTabActive: fgbg(dgTab, dtColorsUiTextPrimaryHeadings,\n",
        "    srTabActive: fgbg(dgTab, dtColorsUiTextPrimaryDisabled,\n",
        P_STRIPS,
        "the selected tab in the inactive tabs' ink"),
    Arm("TC4", ROLES,
        "                      mono = {raBold, raReverse}),\n    # PLAT-50 (the user, 2026-10-02: \"the black",
        "                      mono = {raBold}),\n    # PLAT-50 (the user, 2026-10-02: \"the black",
        P_MONO,
        "monochrome: the selected tab without reverse video"),
    # TC5 RE-AIMED 2026-10-17: the window's strips no longer read
    # `chrome.tabStyle` (only the root menu button does); the selected tab's
    # ground is set in `main`'s strip loop — lifted onto the window's ground
    # on a focused strip, its pane's ground elsewhere. The defect leaves the
    # focused strip's selected tab on the strip's own (focus) ground.
    Arm("TC5", GPUIMAIN,
        '          r.setStyle(tab, "background-color", chromeOf(crTabStripBackground))\n',
        '          discard\n',
        G_STRIPS,
        "GPUI's selected tab on the strip's own ground"),
    # TC5b ADDED 2026-10-17: TC5's original defect, kept on `chrome.tabStyle`
    # where the band's SESSION tabs still read it (the window's strips no
    # longer do); graded by the session-tab grounds the + case now asserts.
    Arm("TC5b", CHROME,
        '       chromeOf(if focused: crTabStripBackground else: crTabActiveBackground))]\n',
        '       chromeOf(if focused: crTabStripBackground else: crTabStripBackground))]\n',
        G3_ADD,
        "GPUI's active session tab on the strip's own ground"),
    # TC6 RE-AIMED 2026-10-17: the desktop's strip is transparent over the
    # window's ground, so only the FOCUSED strip takes `stripStyle` now (the
    # focus colour); the defect drops that ground.
    Arm("TC6", GPUIMAIN,
        "      if focusedHere:\n        for (key, value) in stripStyle(focusedHere):\n"
        "          r.setStyle(strip, key, value)\n",
        "      if focusedHere:\n        discard stripStyle(focusedHere)\n",
        G_STRIPS,
        "GPUI's strip without its own ground"),

    # --- 5. tooltips -----------------------------------------------------------
    Arm("TT1", DCVM,
        '  if chord.len == 0: label else: label & " (" & chord & ")"\n',
        '  if chord.len == 0: label else: label\n',
        V_TOOLTIP,
        "the tooltip drops the key"),
    Arm("TT2", DCVM,
        "  for (id, label) in TransportActions:\n    if id == actionId:\n      return label\n",
        "  for (id, label) in TransportActions:\n    if id != actionId:\n      return label\n",
        R_TOOLTIPS,
        "a control's tooltip carries another control's label"),
    Arm("TT3", TOPBAR,
        "  let a = controlTooltipArea(m, lay, width)\n  if a.width <= 0:\n    return\n",
        "  let a = controlTooltipArea(m, lay, width)\n  if true:\n    return\n",
        S_TOOLTIP,
        "the terminal draws no tooltip under the hovered control"),
    Arm("TT4", WINTOP,
        "  transportTooltip(TransportControls[i].id, chord)\n",
        "  TransportControls[i].label\n",
        G_TOOLTIP,
        "GPUI's hover popover is not the ViewModel's tooltip"),

    # --- 6. the omnibar --------------------------------------------------------
    Arm("OB1", OMNIVM,
        '  OmnibarPlaceholder* = "Navigate to file or run a :command"\n',
        '  OmnibarPlaceholder* = "Search files, :commands, :sym, #tick"\n',
        V_PLACEHOLDER,
        "the omnibar's placeholder is not the desktop palette's words"),
    Arm("OB2", OMNIVM,
        "  let stop = if vm.overwrite and at < vm.query.len: nextBoundary(vm.query, at)\n",
        "  let stop = if false and at < vm.query.len: nextBoundary(vm.query, at)\n",
        V_OVERWRITE,
        "overwrite mode inserts"),
    Arm("OB3", OMNIVM,
        "  if at != vm.cursor:\n    vm.cursor = at\n    vm.changed()\n",
        "  if at != vm.cursor:\n    vm.changed()\n",
        V_CARET,
        "Left / Right never move the caret"),
    Arm("OB4", TUIMAIN,
        "                shape: (if caret.overwrite: ckBlock else: ckBar)),\n",
        "                shape: ckBlock),\n",
        P_OMNIBAR,
        "the terminal's caret is a block while inserting"),
    # OB5 RE-AIMED 2026-12-07 (CTF-M3 slice 4e): the field is painted on its
    # segment's row, the bar's, which moves down below rows of tabs.
    Arm("OB5", TOPBAR,
        "        g.fillSurface(s.row, s.col, s.width, 1, OmnibarGround)\n        g.paint(s.row, s.col, spaces(s.width), OmnibarTextStyle)\n",
        "        g.fillSurface(s.row, s.col, s.width, 1, srSurfaceTopBar)\n        g.paint(s.row, s.col, spaces(s.width),\n                CellStyle(role: srChromeText, surface: srSurfaceTopBar))\n",
        S_FIELD,
        "the omnibar field on the bar's own ground (PLAT-51: the editor's)",
        # The text is painted on the field's surface over the whole box, so
        # the fill alone is invisible; both move together.
        also=((TOPBAR,
               "                if showsPlaceholder: OmnibarPlaceholderStyle\n                else: OmnibarTextStyle)\n",
               "                CellStyle(role: srChromeText, surface: srSurfaceTopBar,\n                          italic: showsPlaceholder))\n"),)),
    Arm("OB6", TOPBAR,
        "        if caret.shown and m.caretDrawn:\n",
        "        if false:\n",
        P_DRAWN,
        "no caret at all where the terminal does not shape its cursor"),
    # OB7 RE-AIMED 2026-10-17: the redesigned field picks its caret once
    # (`let caret`), for the query and the open placeholder alike.
    Arm("OB7", GPUIMAIN,
        '        let caret = if gOmnibar.overwrite: "█" else: "▏"\n',
        '        let caret = if gOmnibar.overwrite: "▏" else: "█"\n',
        G_OMNIBAR,
        "GPUI's caret glyphs swapped between insert and overwrite"),
    Arm("CR1", CARET,
        '  NoShapeTerms* = ["linux", "dumb", ',
        '  NoShapeTerms* = ["dumb", ',
        P_DRAWN,
        "isonim-tui tells the Linux console it shapes its cursor"),
    # DT1 RE-AIMED 2026-10-23: `277ebc777` made the palette ONE view for
    # every renderer, so the DOM variant's copy of the placeholder is gone;
    # the one left is the desktop's input.
    Arm("DT1", DESKPALETTE,
        "draw the same words.\n                placeholder = OmnibarPlaceholder,\n",
        'draw the same words.\n                placeholder = "Search...",\n',
        D_DESKTOP,
        "the desktop's palette (the DOM renderer's input) keeps words of its own"),

    # --- 10. key hints ---------------------------------------------------------
    Arm("KH1", STATUS,
        '      promptSigil(m.mode) & m.prompt\n    else:\n      ""\n',
        '      promptSigil(m.mode) & m.prompt\n    else:\n      "\'n\':step-over \'p\':rev-step"\n',
        H_NOHINTS,
        "a key-hint strip back on the status line"),

    # --- 12. the variables pane -----------------------------------------------
    Arm("VR1", VARS,
        "  let tag = categoryTag(category)\n",
        '  let tag = ""\n',
        S_VARS,
        "no category tag at the start of a row"),
    Arm("VR2", VARS,
        "  srCategoryLocal, srCategoryArgument, srCategoryGlobal,\n",
        "  srCategoryWatch, srCategoryArgument, srCategoryGlobal,\n",
        P_VARS,
        "a local's tag in the watches' colour"),
    Arm("VR3", STATEVM,
        '    ["L", "A", "G", "R", "X", "W"]\n',
        '    ["L", "A", "G", "R", "R", "W"]\n',
        V_CATEGORY,
        "two categories share one letter"),
    Arm("VR4", VARS,
        "  result = @[]\n  for scope in model.scopes:\n    let path = scopePath(scope.kind)\n    if scope.availability == savaUnsupported:\n",
        "  result = @[]\n  for scope in model.scopes:\n    let path = scopePath(scope.kind)\n    result.add VariablesRow(kind: vrkScope, scope: scope.kind, depth: 0,\n                            node: VarNode(path: path, name: $scope.kind))\n    if scope.availability == savaUnsupported:\n",
        S_VARS,
        "a separator row per category is back"),

    # --- 13. dividers ----------------------------------------------------------
    Arm("DV1", SHELL,
        "    let ground = if (row, col + 1) in strips: srTabBar\n                 else: groundOf(regions, row, col + 1)\n",
        "    let ground = if (row, col + 1) in strips: srTabBar\n                 else: srSurfaceCanvas\n",
        S_DIVSURFACE,
        "dividers on the canvas, a ground of their own"),
    Arm("DV2", SHELL,
        "    let role = if focusSide: srBorderFocused else: line\n",
        "    let role = if focusSide: srBorderFocused else: srChromeText\n",
        P_STRIPS,
        "unfocused dividers in the text ink, not the subtle border tier"),

    # ===== PLAT-49 PART B ======================================================
    # --- 8. the call trace: semantic rows -------------------------------------
    Arm("CT1", CALLVM,
        "      result.hasReturn = a.text.len > 0\n",
        "      result.hasReturn = false\n",
        V2_ROW,
        "a call's return value is dropped from its row"),
    Arm("CT2", CALLVM,
        "    result.add CallSegment(kind: csArgName, text: a.name, arg: i + 1)\n",
        "    discard\n",
        V2_PARTS,
        "the argument names are missing from the row's parts"),
    Arm("CT3", STORE,
        "    lines, start, body.getOrDefault(\"totalCallsCount\").getBiggestInt(0).uint64,\n    args = argsTable)\n",
        "    lines, start, body.getOrDefault(\"totalCallsCount\").getBiggestInt(0).uint64)\n",
        R2_ROWS,
        "the native decoder drops every call's arguments and return value"),
    # CT4 RE-AIMED 2026-12-07: b39e640be gave the return value a tooltip,
    # whose decoder repeats this line; the arm is the text's.
    Arm("CT4", STORE,
        "  if v.getOrDefault(\"kind\").getInt(NoneValueKind) == NoneValueKind: return \"\"\n  present(toPValue(v), CalltraceArgBudget).root.text\n",
        "  present(toPValue(v), CalltraceArgBudget).root.text\n",
        V2_WIRE,
        "a call that returned None shows ` => None`"),
    Arm("CT5", CALLVIEW,
        "  of csPunct, csArgName, csArgValue: CellStyle(role: srCallArgs)\n",
        "  of csPunct, csArgName, csArgValue: CellStyle(role: srChromeText)\n",
        S2_ROLES,
        "the terminal paints the arguments in the body text, not their colour"),
    Arm("CT6", CALLVIEW,
        "  of csIndent, csCallee, csIndex: CellStyle(role: srChromeText, bold: current)\n",
        "  of csIndent, csCallee, csIndex: CellStyle(role: srChromeText, bold: false)\n",
        S2_ROLES,
        "the call the debugger is in is not marked"),
    # CT7 RE-AIMED 2026-10-24: PLAT-70 Part I (`44f8cfba8`) draws the rows
    # from the view's `leftCol`, so the toggle's cell is counted from
    # `origin`, not `area.col`.
    Arm("CT7", CALLVIEW,
        "  let toggleCol = origin + call.depth * CallRowIndentCells\n",
        "  let toggleCol = origin + call.depth * CallRowIndentCells + 1\n",
        S2_HIT,
        "a press on the toggle is read one cell to the left of it"),
    # CT8 RE-AIMED 2026-11-09: `e91f95ce8` runs a row press as the named
    # operation `calltrace.go-to-call`; the defect is unchanged.
    Arm("CT8", RUNTIME,
        '  onTarget("calltrace.go-to-call"):\n    outcome.jumpsToCall = true\n',
        '  onTarget("calltrace.go-to-call"):\n    outcome.jumpsToCall = false\n',
        P2_JUMP,
        "a click on a call-trace row goes nowhere"),
    # CT9 RE-AIMED 2026-10-23: `ad7805dbd` moved the terminal's toggle into
    # the hosts' shared driver (`session_driver.toggleCallChildren`).
    # RE-AIMED 2026-12-25 (D-117): the toggle and the menu's Expand All
    # Children / Collapse share `session_driver.showCallChildren`.
    Arm("CT9", SESSDRIVER,
        "  let command = if show: \"ct/expand-calls\" else: \"ct/collapse-calls\"\n",
        "  let command = if show: \"ct/collapse-calls\" else: \"ct/expand-calls\"\n",
        P2_JUMP,
        "the terminal's toggle expands an expanded call instead of collapsing it"),
    Arm("CT10", GPUILEAVES,
        "        of csPunct, csArgName, csArgValue: CallArgsColour\n",
        "        of csPunct, csArgName, csArgValue: CallTextColour\n",
        G2_ROWS,
        "GPUI draws the arguments in the body text, not their colour"),
    # CT11 RE-AIMED 2026-10-23: `ad7805dbd`: GPUI's row press goes to the
    # call through the shared driver (`session_driver.jumpToCall`).
    # CT11 RE-AIMED again 2026-11-09: `e91f95ce8` runs GPUI's row press as
    # the named operation `calltrace.go-to-call`.
    Arm("CT11", GPUIMAIN,
        "    let why = gSession.jumpToCall(c.target.index)\n",
        "    let why = \"\"\n",
        G2_JUMP,
        "a press on a GPUI call-trace row goes nowhere"),
    Arm("CT12", NATIVEHOST,
        "  vm.selectEntry(currentCallInSectionOf(lines, s.getCurrentRRTicks(), names,\n",
        "  vm.selectEntry(currentCallInSectionOf(lines, s.getCurrentRRTicks(), @[\"?\"],\n",
        G2_ROWS,
        "GPUI selects no call where the desktop selects the current one"),
    Arm("CT13", CALLVM,
        "       l.depth == stack.len - 1:\n",
        "       l.depth == stack.len:\n",
        S2_ROLES,
        "the current call is looked for one level too deep"),
    # CT14 RE-AIMED 2026-10-23: `730399e0e` made the desktop decode its call
    # trace sections with the shared store (`applyCalltraceResponse`), so its
    # return values come from `callArgsOf`, the line the native decoder uses.
    # CT14 RE-AIMED 2026-12-07: b39e640be added the return value's tooltip
    # to the `__return` argument.
    Arm("CT14", STORE,
        "  if r.len > 0:\n    result.add CallArg(name: \"__return\", text: r,\n",
        "  if false:\n    result.add CallArg(name: \"__return\", text: r,\n",
        D_DESKTOP_B,
        "the desktop's decoder drops the return values again"),

    # --- 14. the event log's columns ------------------------------------------
    Arm("EL1", EVLOGVM,
        "  DefaultHiddenEventLogColumns* = {elcLocation}\n",
        "  DefaultHiddenEventLogColumns*: set[EventLogColumn] = {}\n",
        V2_COLDEF,
        "the location column shows by default"),
    Arm("EL2", EVLOGVM,
        "  reordered.insert(col, to)\n",
        "  reordered.add col\n",
        V2_COLMOVE,
        "moving a column always puts it last"),
    Arm("EL3", EVLOGVM,
        "  if col in c.hidden or c.visibleColumns.len <= 1:\n",
        "  if col in c.hidden:\n",
        V2_COLHIDE,
        "the last visible column can be hidden"),
    # EL4 RE-AIMED 2026-10-24: `44f8cfba8` moved the layout decisions into
    # one geometry record; the header is its `header` field.
    Arm("EL4", EVLOGVIEW,
        "  result.header = area.height > 2\n",
        "  result.header = false\n",
        S2_LOGHEAD,
        "the terminal's event log draws no column header"),
    # EL5 RE-AIMED 2026-10-21 (PLAT-70 Part B): the rows and the header are
    # laid out by ONE table, `columnCellsOf`; hidden columns enter there.
    # RE-AIMED AGAIN 2026-10-24: `44f8cfba8` lays the cells out from one
    # `TableFit`, so the loop under `shown` walks the fit, not `at`.
    Arm("EL5", EVLOGVIEW,
        "  let shown = model.columns.visibleColumns\n  for k, col in shown:\n",
        "  let shown = model.columns.order\n  for k, col in shown:\n",
        S2_LOGHEAD,
        "the terminal's rows draw every column, hidden ones included"),
    # EL6 RE-AIMED 2026-12-01: the columns are saved right after they are
    # set, before they are described.
    Arm("EL6", RUNTIME,
        "  rt.app.eventLog.columns = c\n  if not rt.saveEventLogLayout.isNil:\n",
        "  if not rt.saveEventLogLayout.isNil:\n",
        P2_LOG,
        "`:column-show` reports a change it never makes"),
    # EL7 RE-AIMED 2026-10-17: the GPUI event log is drawn natively by
    # `leaves.renderEventLog` (the desktop's table); the vocabulary table
    # this arm hid columns in no longer reaches the window. Same defect there.
    Arm("EL7", GPUILEAVES,
        "  let shown = vm.columns.val.visibleColumns\n",
        "  let shown = vm.columns.val.order\n",
        G2_LOG,
        "GPUI's table draws every column, hidden ones included"),
    # EL8 RE-AIMED 2026-10-23: `1c18341dd` made the desktop Event Log ONE
    # view over its ViewModel; its header and its rows take the shown columns
    # from `visibleColumns`, and the arm draws every column in both.
    Arm("EL8", DESKEVLOGVIEW,
        "    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      renderEventCell",
        "    proc(): seq[EventLogColumn] = vm.columns.val.order,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      renderEventCell",
        D_DESKTOP_B,
        "the desktop shows the location column again",
        also=((DESKEVLOGVIEW,
               "    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      ui(r):\n        span(class = columnClass(col()), `data-column`",
               "    proc(): seq[EventLogColumn] = vm.columns.val.order,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      ui(r):\n        span(class = columnClass(col()), `data-column`"),)),

    Arm("EL9", TUISESSION,
        "  if keptColumns.order.len > 0:\n    rt.app.eventLog.columns = keptColumns\n",
        "  if false:\n    rt.app.eventLog.columns = keptColumns\n",
        P2_LOG,
        "the user's columns are thrown away at the next stop"),
    Arm("EL10", OMNISRC,
        "  result.add commandsOf(menu)\n  result.add eventLogColumnCommands()\n",
        "  result.add commandsOf(menu)\n",
        V2_LOGCMD,
        "the omnibar cannot find the event log's column commands"),
    Arm("EL11", RUNTIME,
        "    rt.note(rt.runColumnVerb(verb, eventLogColumnTitle(col.column)))\n",
        "    rt.note(verb)\n",
        S2_LOGCMD,
        "the terminal's omnibar column command changes nothing"),
    Arm("EL12", GPUIMAIN,
        "        else: vm.toggleColumn(col.column)\n",
        "        else: false\n",
        G2_LOGCMD,
        "GPUI's omnibar column command shows and hides nothing"),

    # --- 11. GoldenLayout's drop zones ----------------------------------------
    # PLAT-51 part B: the zones are the shared PORT of GoldenLayout's
    # hit-testing (`golden_layout_hit`); these arms aim at it.
    Arm("DZ1", GLHIT,
        "  GlEdgeShare* = 0.25\n",
        "  GlEdgeShare* = 0.125\n",
        V2_ZONES,
        "the edge zones an eighth of the body deep, not GoldenLayout's quarter"),
    Arm("DZ2", GLHIT,
        "  NativeCentreShare* = 1.0 / 3.0\n",
        "  NativeCentreShare* = 0.0\n",
        V2_ZONES,
        "no centre to join: the middle splits top / bottom"),
    Arm("DZ3", GLHIT,
        "  if x < halfX: tabIndex\n",
        "  if true: tabIndex\n",
        V2_HALVES,
        "a drop on a tab's right half still inserts before it"),
    Arm("DZ4", BINDING,
        "                     content: pxOf(CellArea(col: box.col, row: box.row + 1,\n                                            width: box.width,\n                                            height: max(0, box.height - 1)),\n",
        "                     content: pxOf(CellArea(col: box.col, row: box.row + 1,\n                                            width: max(0, box.height - 1),\n                                            height: box.width),\n",
        S2_SWEEP,
        "the terminal measures the zones against the body's transposed extent"),
    Arm("DZ5", BINDING,
        "        st.tabs.add pxOf(CellArea(col: box.col + span.startCol, row: box.row,\n",
        "        st.tabs.add pxOf(CellArea(col: box.col + span.startCol + span.width div 2, row: box.row,\n",
        S2_HALVES,
        "the terminal's tabs measured half a tab right: a right half inserts before"),
    Arm("DZ6", BINDING,
        "    if region.area.row == bounds.row and bounds.height > 1:\n",
        "    if false:\n",
        S2_LONE,
        "a lone pane's strip is in its drop body: a drop there splits"),
    # Anchored on the line before (codetracer a15899931 added a second,
    # identical line in another proc): the same `tabAtCell` site.
    Arm("DZ7", BINDING,
        "    return none(PaneKind)\n  let info = nodeInfoAtPath(b.layout.tree, childPathOf(stackPath.get, at))\n",
        "    return none(PaneKind)\n  let info = nodeInfoAtPath(b.layout.tree, childPathOf(stackPath.get,\n                                                      min(at + 1, region.tabs.high)))\n",
        S2_HALVES,
        "a click on a tab activates its neighbour"),
    Arm("DZ8", WINGEOM,
        "                     content: glOf(n.body))\n",
        "                     content: glOf(PxRect(x: n.body.x, y: n.body.y, w: n.body.h, h: n.body.w)))\n",
        G2_ZONES,
        "GPUI measures the zones against the body's transposed extent"),
    Arm("DZ9", WINGEOM,
        "      st.tabs.add glOf(t)\n",
        "      st.tabs.add glOf(PxRect(x: t.x + t.w div 2, y: t.y, w: t.w, h: t.h))\n",
        G2_ZONES,
        "GPUI's tabs measured half a tab right: a right half inserts before"),

    # --- 9. the footer's auto-hide panels -------------------------------------
    Arm("FT1", BINDING,
        "    CellArea(col: body.col + left + lead, row: body.row + body.height,\n",
        "    CellArea(col: body.col + left + lead, row: body.row + body.height - DockStripThickness,\n",
        S2_FOOTER,
        "the footer labels on a body row above the status line again"),
    Arm("FT2", SHELL,
        "    let sc = min(width, footerEnd)\n",
        "    let sc = 0\n",
        S2_FOOTER,
        "the status text drawn under the labels"),
    Arm("FT3", BINDING,
        "  else:\n    b.dispatch(cmdOpenDocked(pane))\n",
        "  else:\n    b.beginRevealDock(pane)\n",
        S2_DOCK,
        "a click on a label shows its pane as an overlay, not docked"),
    Arm("FT4", BINDING,
        "      of leBottom:\n        result.inner.height -= band.height\n",
        "      of leBottom:\n        discard\n",
        S2_DOCK,
        "the open pane is drawn over the arrangement, which keeps its rows"),
    Arm("FT5", LAYMODEL,
        "        let want = if opening: i == at\n",
        "        let want = if opening: i == at or next.docked[i].open\n",
        V2_OPEN,
        "opening a docked pane leaves another one open"),
    # FT7/FT8 RE-AIMED: the delays are the caller's (`initAutoHideHover`'s
    # parameters, CodeTracer's values in `codetracer_panes`), so the timer
    # lines read the machine's own field; the defect is unchanged.
    Arm("FT7", HOVER,
        "      h.pendingAt = nowMs + h.previewDelayMs\n",
        "      h.pendingAt = nowMs\n",
        V2_HOVER,
        "the preview opens the moment the pointer arrives"),
    Arm("FT8", HOVER,
        "      h.leaveAt = nowMs + h.leaveDelayMs\n",
        "      h.leaveAt = nowMs\n",
        V2_HOVER,
        "the preview closes the moment the pointer leaves"),
    Arm("FT9", RUNTIME,
        "        rt.autoHidePointer(event, nowMs, result)\n",
        "        discard\n",
        P2_HOVER,
        "the terminal's pointer passing over a label previews nothing"),
    # FT10 RE-AIMED 2026-10-21 (PLAT-70 Part B): the same clock line now
    # also ticks the table cells' hover (`or rt.tickCellHover`).
    Arm("FT10", TUIMAIN,
        "      # the pointer rested on a label, a dismissal due after it left.\n      let hoverChanged = rt.tickAutoHide(nowMs()) or\n",
        "      # the pointer rested on a label, a dismissal due after it left.\n      let hoverChanged = false or\n",
        P2_HOVER,
        "the terminal's loop never runs the hover's clock"),
    # FT11 RE-AIMED 2026-11-14: `24a718a9f2` routes a label's click through
    # the pointer keymap; `layout.toggle-docked-pane` in the window docks the
    # pane open or closes it. Graded in `window_gestures.nim` after that
    # change it SURVIVED (no case noticed): the code it mutated no longer
    # decides. Same defect, in the code that now carries it.
    Arm("FT11", GPUIMAIN,
        "    applyGestureCommand(r, if open: cmdCloseDocked(c.target.pane)\n                           else: cmdOpenDocked(c.target.pane))\n",
        "    applyGestureCommand(r, cmdCloseDocked(c.target.pane))\n",
        G2_DOCK,
        "a GPUI label click never docks its pane open"),
    # FT12 RE-AIMED 2026-10-17: the desktop's layout runs directly into its
    # status bar (no gap), so the area's cut is at the footer's own top.
    Arm("FT12", WINGEOM,
        "    result.area.h = max(1, result.footer.y - result.area.y)\n",
        "    discard\n",
        G2_FOOTER,
        "GPUI's layout area runs under its footer"),
    Arm("FT13", GPUIMAIN,
        "      if $k == slot:\n        label = some(k)\n",
        "      if $k == slot & \"?\":\n        label = some(k)\n",
        G2_HOVER,
        "GPUI's pointer over a label previews nothing"),
    Arm("FT14", WINGEOM,
        "      of leBottom:\n        result.inner.h = max(1, result.inner.h - band.h - ChromeGapPx)\n",
        "      of leBottom:\n        discard\n",
        G2_DOCK,
        "GPUI draws the open pane over the arrangement"),

    # --- 7. session tabs -------------------------------------------------------
    # ST1 RE-AIMED 2026-12-07: 6b9b07e91 moved the tab's progress from its
    # words to its pie (`session_tabs.pieOf`); with no milestones the pie
    # shows unknown progress.
    Arm("ST1", SESSTABS,
        "                   a.completed, a.total, puMilestones))\n",
        "                   0, 0, puMilestones))\n",
        S2_PIE,
        "a tab whose agent works shows no progress"),
    Arm("ST2", SESSTABS,
        "  if p.len > 0:\n    result.add \" — \" & p\n",
        "  if false:\n    result.add \" — \" & p\n",
        V2_AGENT,
        "the tab's tooltip leaves out the agent's progress"),
    Arm("ST3", SESSTABS,
        "                              closable: ids.len > 1,\n",
        "                              closable: true,\n",
        S2_REALTABS,
        "a lone session's tab offers a close control"),
    # ST4 RE-AIMED 2026-12-07 (CTF-M3 slice 4e): the terminal's tabs are
    # the caption strip's, whose gap the layout reads from its metrics.
    Arm("ST4", TOPBAR,
        "  var metrics = CaptionStripCells\n",
        "  var metrics = CaptionStripCells\n  metrics.gap = 0\n",
        S2_TABS,
        "the terminal's session tabs run together with no bar between"),
    # ST5 RE-AIMED 2026-12-07: 6b9b07e91 moved a tab's role into
    # `sessionTabRole`, which its ground and its pie's ink also read.
    Arm("ST5", TOPBAR,
        "  if active: srTabActive else: srSessionTab\n",
        "  if active: srTabActive else: srTabInactive\n",
        S2_TABS,
        "an inactive session tab on the strips' raised ground"),
    Arm("ST6", TOPBAR,
        "          return TopBarHit(kind: thTabClose, index: s.index)\n",
        "          return TopBarHit(kind: thTab, index: s.index)\n",
        S2_TABS,
        "a press on a tab's × activates it instead of closing it"),
    Arm("ST7", TOPBAR,
        "    m.tabs[m.hoveredTab].tooltip\n",
        "    \"\"\n",
        S2_TABTIP,
        "a hovered session tab shows no tooltip"),
    # ST8 RE-AIMED 2026-12-07 (CTF-M3 slice 4e): the tabs are placed by the
    # shared fit, whose `gap` sets the room between them.
    Arm("ST8", WINTOP,
        "  let fit = captionStripFitOf(CaptionStripPx, tabCount, active,\n",
        "  let fit = captionStripFitOf(CaptionStripMetrics(tabMin: CaptionStripPx.tabMin, tabMax: CaptionStripPx.tabMax, gap: 0), tabCount, active,\n",
        G2_TABS,
        "GPUI's session tabs run together with no gap"),
    # ST9 RE-AIMED 2026-12-07: 6b9b07e91 replaced the tab's indicator glyph
    # with the progress pie, which the window draws (`main.nim`); PLAT-54's
    # live session reads it off the window's render plan.
    Arm("ST9", GPUIMAIN,
        "      let pie = pieOf(t.agent)\n      if pie.isSome:\n        r.appendChild(b, drawPie(",
        "      let pie = pieOf(t.agent)\n      if false:\n        r.appendChild(b, drawPie(",
        G4_AGENTPIE,
        "GPUI's tab draws no indicator for a working agent"),

    # --- the leftover: a click says nothing -----------------------------------
    Arm("LO1", RUNTIME,
        "  if acted.status in MouseNoteStatuses or\n     (inGesture and acted.status != lasNoGesture):\n",
        "  if acted.status != lasNoGesture or\n     (inGesture and acted.status != lasNoGesture):\n",
        P2_CLICKS,
        "a tab click echoes its layout command on the status line again"),

    # --- review (2026-10-03): the footer in the desktop's order ---------------
    Arm("FO1", SHELL,
        "    if lead > 0:\n      # In the status line's own text colour",
        "    if false:\n      # In the status line's own text colour",
        S3_ORDER,
        "the status row draws no file info before its labels"),
    Arm("FO2", BINDING,
        "    let lead = max(0, min(footerLead, body.width - left - right))\n",
        "    let lead = 0\n",
        S3_ORDER,
        "the bottom labels start the row, over the file info"),
    Arm("FO3", TUIAPP,
        "    app.layoutBinding.footerLead = footerLeadCells(fileInfo)\n",
        "    discard footerLeadCells(fileInfo)\n",
        P2_HOVER,
        "the binding's hit-test does not know the file info's width: a label is "
        "not where it is drawn"),
    Arm("FO4", GPUIMAIN,
        "                           footerLeadPx(footerInfo()))\n",
        "                           0)\n",
        G2_FOOTER,
        "GPUI's labels over its footer's file info"),
    Arm("FO5", FOOTERINFO,
        "  @[footerLanguageName(path), FooterEncoding]\n",
        "  @[\"Text\", FooterEncoding]\n",
        V3_INFO,
        "the file info names no language"),

    # --- review: GoldenLayout's ground bands split the whole layout ----------
    Arm("RB1", GLHIT,
        "  GlSideAreaPx* = 50.0\n",
        "  GlSideAreaPx* = 25.0\n",
        V3_BAND,
        "the ground band half as deep as GoldenLayout's"),
    Arm("RB2", BINDING,
        "    ground: pxOf(geom.inner, cw, ch),\n",
        "    ground: pxOf(CellArea(), cw, ch),\n",
        S3_EDGE,
        "the terminal has no ground band: an edge drop splits a pane"),
    Arm("RB10", BINDING,
        "    ground: pxOf(geom.inner, cw, ch),\n",
        "    ground: pxOf(CellArea(), cw, ch),\n",
        P3_EDGE,
        "the shipped binary has no ground band: a drag to the layout's right "
        "edge splits the pane there"),
    Arm("RB3", GLHIT,
        "                      surface: s.header.surfaceOf)\n",
        "                      surface: s.element.surfaceOf)\n",
        S3_EDGE,
        "a stack's header loses to the band (getArea's smallest-area rule)"),
    Arm("RB4", LAYMODEL,
        "      if tree.kind == containerKind and tree.children.len > 0:\n",
        "      if false:\n",
        V3_JOIN,
        "a root that runs that way is wrapped again instead of joined"),
    Arm("RB5", LAYMODEL,
        "        let half = effectiveWeight(sibling) * 0.5\n",
        "        let half = effectiveWeight(sibling) * 1.0\n",
        V3_JOIN,
        "the newcomer takes a whole share, not half the end sibling's"),
    Arm("RB6", WINGEOM,
        "    result.geom.rootIsStack = g.nodes[g.root].kind == gnTabs\n",
        "    result.geom.rootIsStack = true\n",
        G2_ZONES,
        "GPUI has no ground band"),
    Arm("RB7", INTERACT,
        "  of leRight: (saRow, ssAfter)\n",
        "  of leRight: (saRow, ssBefore)\n",
        V3_ROOTDROP,
        "a drop on the right band puts the pane on the left"),
    Arm("RB9", BINDING,
        "  for a in glSideAreas(ground):\n",
        "  for a in glSideAreas(pxOf(geom.inner, m.cellW / 3.0, m.cellH / 3.0)):\n",
        S3_EDGE,
        "the terminal's band three times GoldenLayout's 50 px: a pane's own "
        "edge zone lost to it"),
    Arm("RB8", LAYMODEL,
        "        let inner = copyOf(tree)\n        let share = tree.weight\n        inner.weight = 0.0\n",
        "        let inner = copyOf(tree)\n        let share = tree.weight\n        inner.weight = 3.0\n",
        V3_WRAP,
        "the wrapped root keeps three shares to the newcomer's one"),

    # --- review: the current call on its ground ------------------------------
    # CG1 RE-AIMED 2026-10-24: `44f8cfba8` paints each row into its own
    # one-row table grid before it is placed, so the ground is painted there.
    Arm("CG1", CALLVIEW,
        "    if isCurrent:\n      table.paint(0, 0, spaces(tableW), CurrentRowFill)\n",
        "    if false:\n      table.paint(0, 0, spaces(tableW), CurrentRowFill)\n",
        S2_ROLES,
        "the call the debugger is in is on the pane's own ground"),
    Arm("CG2", ROLES,
        "    srSurfaceActiveRow: bgOnly(dgSurface, dtColorsUiSurfacePrimarySecondaryHover,\n",
        "    srSurfaceActiveRow: bgOnly(dgSurface, dtColorsUiSurfaceBasePanel,\n",
        P2_ROWSCUR,
        "the active-row ground is the panel's: nothing marks the row"),
    Arm("CG3", GPUILEAVES,
        '                                                (if selected: "-active" else: "")))\n',
        '                                                (if false: "-active" else: "")))\n',
        G2_ROWS,
        "GPUI's selected row keeps the plain toggle, not the desktop's active "
        "one (re-aimed 2026-10-17: the muted toggle colour it targeted was "
        "removed with the redesign; the toggle is an SVG now)"),

    # --- review: the session strip's "+" ---------------------------------------
    Arm("NT1", TOPBAR,
        "  if m.canAddTab and take(NewSessionTabCells + 1):\n",
        "  if false and take(NewSessionTabCells + 1):\n",
        S3_ADD,
        "the terminal's strip has no \"+\""),
    Arm("NT2", RUNTIME,
        "    rt.openOmnibar(OpenRecordingQuery)\n",
        "    rt.openOmnibar()\n",
        S3_ADDRUN,
        "the \"+\" opens the plain omnibar"),
    Arm("NT3", RUNTIME,
        "      let why = rt.app.recordingOpener(entry.target)\n",
        "      let why = \"\"\n",
        S3_ADDRUN,
        "the chosen recording never reaches the host"),
    Arm("NT4", OMNIVM,
        "    if needle.contains('/'):\n"
        "      result.add OmnibarResult(entry: OmnibarEntry(\n"
        "        kind: omRecording,",
        "    if false:\n"
        "      result.add OmnibarResult(entry: OmnibarEntry(\n"
        "        kind: omRecording,",
        V3_OPEN,
        "a typed path is not offered"),
    Arm("NT5", TUIMAIN,
        "        if app.shell.activeSessionId() != shownId:\n",
        "        if false:\n",
        P3_ADD,
        "a tab click switches the strip, not the panes"),
    Arm("NT6", TUIMAIN,
        "    if sessions.hasKey(int(id)):\n      sessions[int(id)].close()\n",
        "    if false:\n      sessions[int(id)].close()\n",
        P3_ADD,
        "a closed tab's engine keeps running"),
    # NT7 RE-AIMED 2026-12-31: a tab shows its session in the mode it is in
    # (`showSessionInItsMode`, Ctrl+F5's Edit mode), the replay in Debug mode.
    Arm("NT7", GPUIMAIN,
        "  discard gShell.app.activateTab(index)\n  showSessionInItsMode(r, gShell.app.activeSessionId())\n",
        "  discard gShell.app.activateTab(index)\n",
        G3_ADD,
        "GPUI's tab click switches the strip, not the window"),
    # NT8 RE-AIMED 2026-10-17: the caption bar's row ends at `x1` (the
    # measured desktop bar); the "+" is laid out against it.
    # RE-AIMED again 2026-12-05: the tabs' room now ends at `stripEnd`, before
    # the inbox group the bar keeps at its end; the defect is unchanged.
    # NT8 RE-AIMED 2026-12-07 (CTF-M3 slice 4e): the "+" is placed with the
    # Agent Harbor item as the fit's add slot, at the strip's end.
    Arm("NT8", WINTOP,
        "      if canAddTab:\n        result.segs.add GTopSeg(part: gtTabAdd,\n",
        "      if false:\n        result.segs.add GTopSeg(part: gtTabAdd,\n",
        G3_ADD,
        "GPUI's band has no \"+\""),
    Arm("NT9", NATIVEHOST,
        "    if traceFolderProblem(path).len == 0:\n      found.add path\n",
        "    if false:\n      found.add path\n",
        P3_ADD,
        "the \"+\" lists no recording"),
    Arm("NT10", GPUISHELL,
        "  shell.bindings[int(id)] = session\n  shell.syncSessionLayouts()\n",
        "  shell.syncSessionLayouts()\n",
        G3_ADD,
        "GPUI's window keeps the first session's ViewModels in every leaf"),

    # --- review: the desktop's column menu --------------------------------------
    # EM1 RE-AIMED 2026-10-23: the desktop's table is no longer rebuilt by
    # its host when the columns change (`1c18341dd`): the generic view's
    # header and rows read `vm.columns` in the closures that key them, so a
    # menu change redraws them. The arm reads the columns UNTRACKED in both,
    # so the menu changes the ViewModel and the table stays as it was.
    Arm("EM1", DESKEVLOGVIEW,
        "    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      renderEventCell",
        "    proc(): seq[EventLogColumn] = untrack(proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns),\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      renderEventCell",
        D_DESKTOP_B,
        "the desktop's column menu changes the ViewModel and not the table",
        also=((DESKEVLOGVIEW,
               "    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      ui(r):\n        span(class = columnClass(col()), `data-column`",
               "    proc(): seq[EventLogColumn] = untrack(proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns),\n    proc(col: proc(): EventLogColumn; index: proc(): int): N =\n      ui(r):\n        span(class = columnClass(col()), `data-column`"),
              (DESKEVLOGVIEW,
               "import isonim/core/[signals, computation]\n",
               "import isonim/core/[signals, computation, batch]\n"))),
    # EM2 retired: the desktop menu's move arrows it mutated were replaced by
    # dragging a row (`placeColumn`; docs/UI-Design-Decisions.md, D-07).
]

DECLARED_SURVIVORS: list = []


@dataclass
class RunResult:
    rc: int
    passed: list = None
    failed: list = None
    ran: bool = True
    hung: bool = False
    output: str = ""

    def __post_init__(self):
        if self.passed is None:
            self.passed = []
        if self.failed is None:
            self.failed = []

    @property
    def total(self) -> int:
        return len(self.passed) + len(self.failed)


def digest(path: str) -> str:
    return hashlib.sha256((ROOT / path).read_bytes()).hexdigest()


def read_source(path: str) -> str:
    return (ROOT / path).read_bytes().decode("utf-8", errors="surrogateescape")


def write_source(path: str, text: str) -> None:
    (ROOT / path).write_bytes(text.encode("utf-8", errors="surrogateescape"))


def lane_flags(lane: str) -> list:
    """The lane's extra flags, read from `ci/lib/test-lane-files.sh` rather
    than spelled here (Verification-Harness-Traps §14)."""
    return subprocess.run(
        ["bash", "-c", ". ci/lib/test-lane-files.sh >/dev/null 2>&1 && "
         f"test_lane_extra_flags {lane}"],
        cwd=ROOT, capture_output=True, text=True).stdout.split()


def suite_env() -> dict:
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = str(SHIM) + ":" + env.get("LD_LIBRARY_PATH", "")
    env["CODETRACER_REPO_ROOT"] = str(ROOT)
    # Never the user's own remembered layout (a remembered arrangement from
    # would be read by every suite that spawns the product).
    state = Path(tempfile.gettempdir()) / f"plat49-mutation-state-{os.getuid()}"
    state.mkdir(parents=True, exist_ok=True)
    env["CODETRACER_TUI_LAYOUT_DIR"] = str(state)
    env["XDG_STATE_HOME"] = str(state)
    return env


def artefacts_for(path: str) -> tuple:
    stem = Path(path).stem
    base = Path(tempfile.gettempdir()) / f"plat49-mutation-{os.getuid()}"
    base.mkdir(parents=True, exist_ok=True)
    return str(base / stem), str(base / f"nc-{stem}")


def run_gate(path: str, marker: str) -> RunResult:
    try:
        proc = subprocess.run(["bash", path], cwd=ROOT, capture_output=True,
                              text=True, timeout=SUITE_TIMEOUT,
                              encoding="utf-8", errors="replace",
                              env=suite_env())
    except subprocess.TimeoutExpired:
        return RunResult(rc=1, ran=False, hung=True)
    out = proc.stdout + proc.stderr
    res = RunResult(rc=proc.returncode, output=out)
    name = "gate:" + path
    if proc.returncode == 0:
        res.passed.append(name)
    elif marker in out:
        res.failed.append(name)
    else:
        # Red for another reason (it did not build, a download failed): not
        # the gate's verdict on the subject, so not a kill.
        res.ran = False
        print(f"      ---- {path}: red without its marker {marker!r} ----")
        for line in out.splitlines()[-15:]:
            print("      " + line)
    return res


def run_electron(path: str, grep: str) -> RunResult:
    """The real desktop: the capture script builds this checkout's desktop
    JavaScript into a prefix and runs the Playwright spec filtered to `grep`.
    Playwright's own summary decides: `1 passed` is green, `1 failed` a kill,
    anything else (no test ran, the prefix did not build) is not a verdict."""
    env = suite_env()
    # `just test-e2e` runs Playwright from `$CODETRACER_REPO_ROOT_PATH`, which
    # the dev shell points at the MAIN checkout: pin it to this one.
    env["CODETRACER_REPO_ROOT_PATH"] = str(ROOT)
    # THE CAPTURE WRITES ITS ANSWERS FILES, and a run of a MUTATED desktop
    # writes the mutant's answers: put every one back as it was, so a graded
    # arm can never leave the committed reference describing the mutant (a
    # whole grade once left the event log's location column visible in
    # `plat49-panes.electron.json`, and the reference suite read it).
    saved = {a: a.read_bytes() for a in ANSWER_FILES if a.exists()}
    try:
        proc = subprocess.run(["bash", suite_file(path), "-g", grep], cwd=ROOT,
                              capture_output=True, text=True,
                              timeout=ELECTRON_TIMEOUT, encoding="utf-8",
                              errors="replace", env=env)
    except subprocess.TimeoutExpired as hung:
        # The capture names each step as it starts (`PLAT-49: ... step:`), so
        # what it printed before the kill says which step did not finish.
        print(f"      ---- {path}: NO RESULT AFTER {ELECTRON_TIMEOUT}s;"
              " what the capture printed ----")
        for stream in (hung.stdout, hung.stderr):
            text = (stream.decode("utf-8", "replace")
                    if isinstance(stream, bytes) else (stream or ""))
            for line in text.splitlines()[-15:]:
                print("      " + line)
        return RunResult(rc=1, ran=False, hung=True)
    finally:
        for a in ANSWER_FILES:
            if a in saved:
                a.write_bytes(saved[a])
            elif a.exists():
                a.unlink()
    out = proc.stdout + proc.stderr
    res = RunResult(rc=proc.returncode, output=out)
    name = "gate:" + path
    if re.search(r"^\s*1 passed", out, re.M) and proc.returncode == 0:
        res.passed.append(name)
    elif re.search(r"^\s*1 failed", out, re.M):
        res.failed.append(name)
    else:
        res.ran = False
        print(f"      ---- {path}: no Playwright verdict; last 15 lines ----")
        for line in [l for l in out.splitlines()
                     if "keysym" not in l and "xkbcomp" not in l][-15:]:
            print("      " + line)
    return res


def run_one(path: str, case: str | None = None) -> RunResult:
    backend, lane = SUITE_KIND[path]
    if backend == "gate":
        return run_gate(path, lane)
    if backend == "electron":
        return run_electron(path, lane)
    binary, nimcache = artefacts_for(path)
    flags = ["--hints:off", "--warnings:off", *lane_flags(lane),
             "--nimcache:" + nimcache]
    filt = [case] if case else []
    try:
        if backend == "js":
            out_js = binary + ".js"
            comp = subprocess.run(
                ["nim", "js", "-d:nodejs", *flags, "-o:" + out_js, path],
                cwd=ROOT, capture_output=True, text=True,
                timeout=SUITE_TIMEOUT, encoding="utf-8", errors="replace",
                env=suite_env())
            if comp.returncode != 0:
                proc = comp
            else:
                proc = subprocess.run(
                    ["node", out_js, *filt], cwd=ROOT, capture_output=True,
                    text=True, timeout=SUITE_TIMEOUT, encoding="utf-8",
                    errors="replace", env=suite_env())
        elif path in UNISOLATED_SUITES:
            # Compiled in the ordinary environment, RUN with the harness's own
            # isolation removed and HOME a throwaway: the forced import is then
            # the only thing isolating the suite (S1), and a regression writes
            # into the throwaway home, never the developer's.
            comp = subprocess.run(
                ["nim", "c", *flags, "-o:" + binary, path],
                cwd=ROOT, capture_output=True, text=True,
                timeout=SUITE_TIMEOUT, encoding="utf-8", errors="replace",
                env=suite_env())
            if comp.returncode != 0:
                proc = comp
            else:
                env = suite_env()
                env.pop("XDG_STATE_HOME", None)
                env.pop("CODETRACER_TUI_LAYOUT_DIR", None)
                env["HOME"] = tempfile.mkdtemp(prefix="plat49-s1-home-")
                proc = subprocess.run(
                    [binary, *filt], cwd=ROOT, capture_output=True, text=True,
                    timeout=SUITE_TIMEOUT, encoding="utf-8", errors="replace",
                    env=env)
        else:
            proc = subprocess.run(
                ["nim", "c", "-r", *flags, "-o:" + binary, path, *filt],
                cwd=ROOT, capture_output=True, text=True,
                timeout=SUITE_TIMEOUT, encoding="utf-8", errors="replace",
                env=suite_env())
    except subprocess.TimeoutExpired:
        print(f"      ---- {path}: NO RESULT AFTER {SUITE_TIMEOUT}s ----")
        return RunResult(rc=1, ran=False, hung=True)
    out = proc.stdout + proc.stderr
    res = RunResult(rc=proc.returncode, output=out)
    for line in out.splitlines():
        m = RESULT_LINE.match(line)
        if m:
            (res.passed if m.group(1) == "OK" else res.failed).append(m.group(2))
    if res.total == 0:
        res.ran = False
        print(f"      ---- {path}: no result lines; last 20 lines ----")
        for line in out.splitlines()[-20:]:
            print("      " + line)
    return res


def build_tui() -> bool:
    p = subprocess.run(["just", "build-tui"], cwd=ROOT, capture_output=True,
                       text=True, timeout=SUITE_TIMEOUT)
    if p.returncode != 0:
        print("      ---- just build-tui failed; last 15 lines ----")
        for line in (p.stdout + p.stderr).splitlines()[-15:]:
            print("      " + line)
    return p.returncode == 0


def build_gpui() -> bool:
    p = subprocess.run(["just", "build-gpui"], cwd=ROOT, capture_output=True,
                       text=True, timeout=SUITE_TIMEOUT)
    if p.returncode != 0:
        print("      ---- just build-gpui failed; last 15 lines ----")
        for line in (p.stdout + p.stderr).splitlines()[-15:]:
            print("      " + line)
    return p.returncode == 0


def build_for(suite: str) -> bool:
    """Rebuild the binary a suite grades, if it grades one."""
    if suite in BINARY_SUITES:
        return build_tui()
    if suite in GPUI_BINARY_SUITES:
        return build_gpui()
    return True


_ACTIVE: list | None = None
_DIRTY: set = set()
  # binaries last built from a MUTATED tree ("tui", "gpui")


def rebuild_restored() -> bool:
    """Rebuild every binary a mutant left behind, from the restored tree."""
    ok = True
    if "tui" in _DIRTY:
        ok = build_tui() and ok
    if "gpui" in _DIRTY:
        ok = build_gpui() and ok
    _DIRTY.clear()
    if not ok:
        print("the restored tree's binary does not build")
    return ok


def install_restore_on_signal() -> None:
    def handler(signum, _frame):
        if _ACTIVE is not None:
            for path, original in _ACTIVE:
                write_source(path, original)
                print(f"\nsignal {signum}: restored {path} before exiting")
        sys.exit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, handler)


COUNT_CONSTANT = re.compile(
    r"^[ \t]*(?:const[ \t]+)?(ExpectedAssertions|ExpectedRoleCount)\*?[ \t]*="
    r"[ \t]*(\d+)", re.M)


def declared_counts() -> dict:
    found = {}
    for path in TOUCHED:
        for m in COUNT_CONSTANT.finditer(read_source(path)):
            found[m.group(2)] = f"{path}:{m.group(1)}"
    return found


def check_killer_names(problems: int) -> int:
    for name in NAMED_CASES:
        where = CASE_SUITE[name]
        if name.startswith("gate:"):
            if not (ROOT / suite_file(where)).is_file():
                print(f"GATE ABSENT: {where}")
                problems += 1
            continue
        if f'test "{name}"' not in read_source(where):
            print(f"KILLER NAME NOT IN {where}: {name!r}")
            problems += 1
    for arm in ARMS:
        if arm.killer not in NAMED_CASES:
            print(f"{arm.id}: killer {arm.killer!r} is not a declared case name")
            problems += 1
    unused = [c for c in NAMED_CASES if c not in {a.killer for a in ARMS}]
    if unused:
        print(f"NAMED CASES NO ARM KILLS: {unused}")
        problems += 1
    return problems


def needle_scan() -> int:
    problems = 0
    counts = declared_counts()
    print("declared count constants in the touched files: "
          f"{', '.join(f'{v}={k}' for k, v in sorted(counts.items())) or 'none'}")
    for arm in ARMS + DECLARED_SURVIVORS:
        text = arm.find + arm.replace
        if "ExpectedAssertions" in text or "CHECKS:" in text:
            print(f"{arm.id}: NEEDLE QUOTES A COUNT NAME — §10.3")
            problems += 1
        for digits in re.findall(r"\d\d+", text):
            if digits in counts:
                print(f"{arm.id}: NEEDLE QUOTES THE VALUE OF "
                      f"{counts[digits]} ({digits}) — §10.3")
                problems += 1
    armed = {path for arm in ARMS for path, _f, _r in arm.edits()}
    unarmed = [p for p in SUBJECTS if p not in armed]
    if unarmed:
        print(f"SUBJECTS WITH NO ARM: {unarmed}")
        problems += 1
    whys = {}
    for arm in ARMS + DECLARED_SURVIVORS:
        key = arm.why[:60]
        if key in whys:
            print(f"{arm.id}: DUPLICATE justification, shared with {whys[key]}")
            problems += 1
        whys[key] = arm.id
    ids = [a.id for a in ARMS]
    if len(set(ids)) != len(ids):
        print("DUPLICATE ARM ID")
        problems += 1
    for arm in ARMS + DECLARED_SURVIVORS:
        for path, find, _replace in arm.edits():
            n = read_source(path).count(find)
            status = "ok" if n == 1 else "LOST" if n == 0 else "AMBIGUOUS"
            if n != 1:
                problems += 1
            print(f"{arm.id:<4} {status:<10} {n} occurrence(s) in {path}")
    problems = check_killer_names(problems)
    print(f"\n{problems} problems")
    return 0 if problems == 0 else 1


def control_key(path: str) -> str:
    """The name a touched file is recorded under in the control file.

    In-tree subjects are named by their repository-relative path. The sibling
    `isonim-tui` subject lives wherever `$ISONIM_TUI_SRC` points (a worktree,
    a plain `../isonim-tui` checkout, CI's clone), so it is named relative to
    that source root, `isonim-tui/src/...`: an absolute path would make the
    committed control unreadable on every other checkout, while the digest
    still pins the exact bytes graded."""
    p = Path(path)
    if p.is_absolute():
        try:
            return "isonim-tui/src/" + p.relative_to(ISONIM_TUI_SRC_DIR).as_posix()
        except ValueError:
            return path
    return path


def record_control_hashes() -> int:
    lines = [f"{digest(p)}  {control_key(p)}" for p in TOUCHED]
    CONTROL_HASHES.write_text("\n".join(lines) + "\n")
    print(f"recorded {len(lines)} digests in {CONTROL_HASHES}")
    return 0


def check_control_hashes() -> bool:
    if not CONTROL_HASHES.exists():
        print(f"CONTROL DIGESTS ABSENT: {CONTROL_HASHES.name} — run "
              "--needle-scan, review the tree, then --record-control-hashes")
        return False
    recorded = {}
    for line in CONTROL_HASHES.read_text().splitlines():
        if line.strip():
            h, p = line.split(None, 1)
            recorded[p.strip()] = h
    ok = True
    for p in TOUCHED:
        key = control_key(p)
        if key not in recorded:
            print(f"CONTROL DIGEST ABSENT: {key} ({p})")
            ok = False
        elif recorded[key] != digest(p):
            print(f"CONTROL DIGEST MOVED: {key} — re-run --needle-scan BEFORE "
                  "--record-control-hashes (§32)")
            ok = False
    return ok


sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402
from harness_guard import run_log_tag, start_run_log  # noqa: E402


def main() -> int:
    # AN UNDECLARED ARM ID, OR AN EMPTY `--only=`, IS REFUSED before anything
    # is touched (`ci/lib/harness_guard.py`).
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    # Every suite run of this grade is kept, so a failure carries its own
    # evidence (ci/lib/harness_guard.py).
    start_run_log(globals())
    only = None
    for arg in sys.argv[1:]:
        if arg == "--needle-scan":
            return needle_scan()
        if arg == "--enumerate-touched":
            for p in TOUCHED:
                print(p)
            return 0
        if arg == "--record-control-hashes":
            return record_control_hashes()
        if arg.startswith("--only="):
            only = set(arg[len("--only="):].split(","))
        else:
            print(f"unknown argument: {arg}")
            return 2

    if needle_scan() != 0:
        print("REFUSING TO RUN: a needle is lost or ambiguous (§32)")
        return 1
    if not check_control_hashes():
        print("REFUSING TO RUN: a control digest moved or is absent (§32)")
        return 1
    if not os.environ.get("REPLAY_SERVER_BIN"):
        print("REFUSING TO RUN: REPLAY_SERVER_BIN is not exported")
        return 1

    baseline = {p: digest(p) for p in TOUCHED}
    install_restore_on_signal()

    wanted = [a for a in ARMS if not only or a.id in only]
    print("\n== control ==")
    if any(CASE_SUITE[a.killer] in BINARY_SUITES for a in wanted) and \
       not build_tui():
        print("CONTROL: the unmutated terminal binary does not build")
        return 1
    if any(CASE_SUITE[a.killer] in GPUI_BINARY_SUITES for a in wanted) and \
       not build_gpui():
        print("CONTROL: the unmutated GPUI binary does not build")
        return 1
    for path in SUITES:
        if not any(CASE_SUITE[a.killer] == path for a in wanted):
            continue
        control = run_one(path)
        if control.failed or not control.ran or control.rc != 0:
            print(f"CONTROL IS NOT GREEN: {path} rc={control.rc} "
                  f"failed={control.failed}")
            return 1
        missing = [c for c in NAMED_CASES
                   if CASE_SUITE[c] == path and c not in control.passed]
        if missing:
            print(f"CONTROL DID NOT RUN {len(missing)} NAMED CASES in {path}: "
                  f"{missing}")
            return 1
        print(f"control {path}: {control.total} cases, 0 failures")

    problems = 0
    killed = 0
    global _ACTIVE
    for arm in wanted:
        run_log_tag(arm)
        originals = {path: read_source(path) for path, _f, _r in arm.edits()}
        if any(originals[path].count(find) != 1
               for path, find, _r in arm.edits()):
            print(f"{arm.id:<4} HARNESS-FAILURE      needle is not unique")
            problems += 1
            continue
        suite = CASE_SUITE[arm.killer]
        _ACTIVE = list(originals.items())
        for path, find, replace in arm.edits():
            write_source(path, read_source(path).replace(find, replace))
        try:
            if not build_for(suite):
                res = RunResult(rc=1, ran=False)
                print("      the mutated binary did not build")
            else:
                case = None if arm.killer.startswith("gate:") else arm.killer
                res = run_one(suite, case)
        finally:
            for path, original in originals.items():
                write_source(path, original)
            _ACTIVE = None
            for p in TOUCHED:
                if digest(p) != baseline[p]:
                    print(f"{arm.id:<4} HARNESS-FAILURE      {p} did not "
                          "restore to its control bytes")
                    rebuild_restored()
                    return 2
            # The restored tree's binary is rebuilt before the harness exits
            # (`rebuild_restored`), not after every arm: the next arm graded
            # on that binary rebuilds it with its own defect anyway, and no
            # other suite runs it. That halves the builds of a binary arm.
            if suite in BINARY_SUITES or suite in GPUI_BINARY_SUITES:
                _DIRTY.add(suite in BINARY_SUITES and "tui" or "gpui")
        if res.hung:
            verdict, note = "HUNG", f"no result in {SUITE_TIMEOUT}s"
            problems += 1
        elif not res.ran:
            verdict, note = "HARNESS-FAILURE", "the mutation never ran"
            problems += 1
        elif arm.killer in res.failed:
            verdict, note = "killed", arm.killer
            killed += 1
        elif res.failed:
            verdict, note = "MISDIRECTED", f"died in {res.failed[0]!r}"
            problems += 1
        else:
            verdict, note = "SURVIVED", "no case noticed"
            problems += 1
        print(f"{arm.id:<4} {verdict:<16} {note}")
        sys.stdout.flush()

    if not rebuild_restored():
        problems += 1
    print(f"\n{killed}/{len(wanted)} killed, {problems} problem(s)")
    return 0 if problems == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
