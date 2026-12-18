## test_plat50_click_models.nim — PLAT-50, the shared half of the click sweep:
## WHAT A CLICK DOES, as the data both native front-ends read
## (`headless_app/pane_clicks`).
##
##   * the INVENTORY — every desktop click behaviour the milestone's table
##     lists, one row each (`K1` … `K60`), every row with a target, gestures,
##     the desktop's behaviour and a state for each native front-end (done,
##     existing, or n/a with the reason the front-end draws no such target);
##   * the WORD UNDER THE POINTER (`callTokenAt`), Monaco's rule, with Rust's
##     `::` paths and their ambiguity;
##   * the CONTEXT MENUS, built from the facts every front-end reads: a tab's
##     (maximised or not) and a docked pane's label's; the editor's on a plain
##     line, on an enabled and a disabled breakpoint, with breakpoints in the
##     file and elsewhere; a call with children, collapsed, a leaf; a call
##     argument; a variable; an inline value — their labels in the desktop's
##     order, a disabled entry with its reason;
##   * an OPEN MENU (`ContextMenuState`): the keyboard starts on the first
##     enabled entry, Up / Down skip disabled ones and wrap, a pointer may rest
##     on a disabled one, choosing a disabled one does nothing and keeps the
##     menu open, choosing an enabled one closes it and answers its action and
##     target;
##   * the EVENT LOG'S ORDER: a header click orders by its column, again
##     reverses it (`EventLogOrder.clickedHeader`).
##
## The desktop's measured labels are asserted against these models in
## `src/frontend/tui/tests/test_plat50_desktop_reference.nim`. Every subject
## here is pure (values in, values out), on both backends (vm-unit and
## vm-unit-js). No mocks.

import std/[sets, strutils, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import headless_app/pane_clicks
import viewmodels/event_log_vm

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
# 248 -> 246: K30 and K45 left the done sweep (-4 checks) for the two
# retired-rows checks (+2) when the Timeline rows were retired.
# 247 -> 254 (PLAT-58): K58-K60, the Requests rows (+7).
# 254 -> 257 (PLAT-60): K61-K63, the Low Level Code rows (+3).
# 257 -> 260 (PLAT-63): K64-K66, the Verification rows (+3).
# 260 -> 262 (PLAT-62): K67-K68, the Constraints rows (+2).
# 262 -> 268 (PLAT-59): K69-K74, the Visual Replay panes' rows (+6).
# 268 -> 273: K75, the line numbers; the inline menu entry's action and hints.
# 273 -> 283: K76, a Pixel History entry's menu (+10).
# 283 -> 284 (CTF-M3): K77, the top bar's Agent Harbor item (+1, its row).
# 284 -> 285 (CTF-M7): K78, the top bar's inbox group (+1, its row).
# 285 -> 298 (DM-M3): "Remember Moment" on a call (+2), a Scratchpad entry's
#   menu (+7), whose moment a scratchpad pin names (+4).
const ExpectedAssertions = 318
  ## 306 SINCE DM-M4: the editor menu built with no router is checked to
  ## show no chord on any of its 11 entries (DM-AREQ5), in place of three
  ## literal-hint checks.
  ## 306 -> 314: those 11 hints are the documented gestures exactly, and a
  ## routed menu joins chord and gesture (+8: six entries, the red dot with
  ## and without a router).
  ## 314 -> 318 (DM-M3 rework): a flow value's menu names its own step's
  ## moment and place (+4).

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

func rowsWith(state: NativeState; gpui = false): seq[string] =
  ## The ids of every inventory row in `state` for the terminal (or GPUI).
  for b in ClickInventory:
    if (if gpui: b.gpui else: b.terminal) == state:
      result.add b.id

let NothingEnabledMenu = ContextMenuModel(entries: @[
  ContextMenuEntry(label: "a", action: caCopy, enabled: false),
  ContextMenuEntry(label: "b", action: caFind, enabled: false)])
  ## A menu none of whose entries can be chosen. A leaf call's menu used to
  ## be one; DM-AREQ4's "Remember Moment" is enabled on every call.

suite "PLAT-50: the click inventory":

  test "every row K1..K78, once, complete":
    var ids = initHashSet[string]()
    for i, b in ClickInventory:
      ck b.id == "K" & $(i + 1)
      ids.incl b.id
    ck ids.len == ClickInventory.len
    ck ClickInventory.len == 78
    for b in ClickInventory:
      if b.target.len == 0 or b.gestures.card == 0 or b.desktop.len == 0:
        checkpoint("incomplete row " & b.id)
        ck false
      # A row the front-ends do not do says why; one an earlier milestone
      # did names it.
      for state in [b.terminal, b.gpui]:
        if state in {nsNotApplicable, nsExisting, nsRetired} and b.note.len == 0:
          checkpoint("row " & b.id & " is " & $state & " without a note")
          ck false

  test "the rows this milestone implements, by front-end":
    let terminal = rowsWith(nsDone)
    let gpui = rowsWith(nsDone, gpui = true)
    # The sweep's rows, on both front-ends: nothing the desktop does on a
    # target either front-end draws is left undone.
    for id in ["K7", "K10", "K11", "K12", "K13", "K14", "K15", "K17", "K18",
               "K19", "K22", "K23", "K24", "K25", "K26", "K27", "K28",
               "K31", "K33", "K34", "K36", "K37", "K42",
               "K53"]:
      ck id in terminal
      ck id in gpui
    # The Timeline's track and zoom (K30, K44, K45) went with the Timeline
    # panel, on the desktop too: retired on both front-ends, and nothing
    # else is.
    ck rowsWith(nsRetired) == @["K30", "K44", "K45"]
    ck rowsWith(nsRetired, gpui = true) == @["K30", "K44", "K45"]
    # K29 (the Variables pane's hide-other-process-watches toggle, since
    # the one list of variables and watches) is drawn by both front-ends.
    ck "K29" in gpui and "K29" in terminal
    ck behaviour("K20").terminal == nsExisting
    # An argument's left press is the row's: the desktop opens no tooltip.
    ck behaviour("K38").terminal == nsExisting
    ck behaviour("K38").gpui == nsExisting
    # PLAT-52 drew the Terminal Output pane on both native front-ends.
    ck behaviour("K32").terminal == nsDone
    ck behaviour("K32").gpui == nsDone
    # PLAT-57 drew Find in Files on both: its row opens the result.
    ck behaviour("K35").terminal == nsDone and behaviour("K35").gpui == nsDone
    # PLAT-58 drew the Requests pane on both: a row, its menu, the pickers.
    for id in ["K58", "K59", "K60"]:
      ck behaviour(id).terminal == nsDone and behaviour(id).gpui == nsDone
    ck cgDoubleClick in behaviour("K58").gestures
    ck behaviour("K99").id.len == 0
    ck describe(behaviour("K24")).startsWith("K24 Event log: row [click]")

suite "PLAT-50: the word under the pointer (`callTokenAt`)":

  test "the word a column is in, or ends; none on a separator":
    let line = "    return apply_op(symbol, left, right)"
    ck callTokenAt(line, 12).token == "apply_op"      # the `a`
    ck callTokenAt(line, 19).token == "apply_op"      # the last `p`
    ck callTokenAt(line, 20).token == "apply_op"      # the `(` after it
    ck callTokenAt(line, 5).token == "return"
    ck callTokenAt(line, 2).token == ""               # indentation
    ck callTokenAt(line, 0).token == ""
    ck callTokenAt(line, 200).token == ""             # past the line
    ck callTokenAt("", 1).token == ""

  test "Rust widens over `::` and refuses an ambiguous path":
    ck callTokenAt("let v = std::cmp::max(a, b);", 19, rust = true).token ==
      "std::cmp::max"
    let twice = callTokenAt("f(g(1), g(2));", 3, rust = true)
    ck twice.token == "" and twice.error == "Multiple calls of 'g'"
    # Not Rust: no widening, no ambiguity rule.
    ck callTokenAt("f(g(1), g(2));", 3).token == "g"

suite "PLAT-50: the context menus are the desktop's":

  test "a tab's menu, and a docked pane's label's":
    let m = tabContextMenu(paneVcs, maximised = false)
    ck m.labels == @["Pin to Left", "Pin to Bottom", "Pin to Right", "Pin to Top", "Close",
                     MaximiseLabel]
    ck m.target.pane == paneVcs
    ck tabContextMenu(paneVcs, maximised = true).labels[^1] == MinimiseLabel
    for e in m.entries:
      ck e.enabled
    ck m.entries[0].action == caPinLeft and m.entries[4].action == caClosePane
    # `ui/auto_hide`'s strip menu: every OTHER edge, Unpin, Close.
    let bottom = dockLabelContextMenu(paneBuildOutput, leBottom)
    ck bottom.labels == @["Pin to Left", "Pin to Right", "Pin to Top", UnpinLabel, "Close"]
    ck bottom.target.edge == leBottom and bottom.target.pane == paneBuildOutput
    ck bottom.entries[3].action == caUnpin
    ck dockLabelContextMenu(paneVcs, leLeft).labels ==
      @["Pin to Bottom", "Pin to Right", "Pin to Top", UnpinLabel, "Close"]

  test "the editor's menu on a plain line: every entry enabled":
    let m = editorTextContextMenu("/a/main.py", 31,
                                  lineText = "    return left + right",
                                  column = 12, token = "left")
    ck m.labels == @["Copy", "Find", "Jump to line", "Run to Cursor",
                     ReverseRunToCursorLabel, "Jump to call",
                     "Jump forward to call", "Jump backward to call",
                     "Add breakpoint", "Add Inline Breakpoint", "Add tracepoint"]
    ck m.target.line == 31 and m.target.path == "/a/main.py"
    ck m.target.token == "left" and m.target.column == 12
    ck m.target.text == "    return left + right"
    for e in m.entries:
      ck e.enabled
    # DM-AREQ5: a menu built with no router shows no CHORD — every chord is
    # the router's (`test_editor_context_menu_line_motions_and_live_shortcuts`
    # holds them to a real router) — but still documents the pointer
    # gestures (Editor-Pane.md § "The in-app documentation of these
    # gestures"), exactly and nowhere else.
    const gestures = ["", "", "<Middle click on line>, CTRL+<click on line>",
                      "", "", "CTRL+ALT+<click function name>", "", "",
                      "<click left of the line number>", "", "Enter<on line>"]
    for i, e in m.entries:
      ck e.hint == gestures[i]
    # With a router, its chord stands beside the gesture ("chord · gesture"),
    # alone where the entry documents no gesture, and the gesture alone
    # where no key reaches the operation.
    let chordOf: ChordOf = proc(operation: string): string =
      case operation
      of "editor.toggle-breakpoint": "F9"
      of "debugger.run-to-cursor": "Ctrl+F10"
      of "editor.toggle-inline-breakpoint": "Shift+F9"
      else: ""
    let routed = editorTextContextMenu("/a/main.py", 31,
                                       lineText = "    return left + right",
                                       column = 12, token = "left",
                                       chordOf = chordOf)
    ck routed.entries[8].hint == "F9 · <click left of the line number>"
    ck routed.entries[3].hint == "Ctrl+F10"
    ck routed.entries[9].hint == "Shift+F9"
    ck routed.entries[2].hint == "<Middle click on line>, CTRL+<click on line>"
    ck routed.entries[5].hint == "CTRL+ALT+<click function name>"
    ck routed.entries[10].hint == "Enter<on line>"
    let onDot = editorTextContextMenu("p", 31, breakpoint = lbEnabled,
                                      chordOf = chordOf)
    ck onDot.entries[9].action == caDeleteBreakpoint and
       onDot.entries[9].hint == "F9 · <click on the red dot>"
    ck editorTextContextMenu("p", 31, breakpoint = lbEnabled).entries[9].hint ==
       "<click on the red dot>"
    ck m.entries[3].action == caRunToCursor
    ck m.entries[4].action == caReverseRunToCursor
    ck m.entries[5].action == caJumpToCall
    ck m.entries[8].action == caAddBreakpoint
    ck m.entries[9].action == caToggleInlineBreakpoint
    ck m.entries[10].action == caAddTracepoint

  test "the editor's menu on a breakpoint's line":
    let on = editorTextContextMenu("p", 31, breakpoint = lbEnabled,
                                   fileHasBreakpoints = true,
                                   anyBreakpoints = true)
    ck on.labels[8 .. ^1] == @["Disable breakpoint", "Delete breakpoint",
                               "Add Inline Breakpoint", "Delete breakpoints in file",
                               "Delete ALL breakpoints", "Add tracepoint"]
    let off = editorTextContextMenu("p", 31, breakpoint = lbDisabled,
                                    fileHasBreakpoints = true,
                                    anyBreakpoints = true)
    ck off.labels[8] == "Enable breakpoint"
    ck off.entries[8].action == caEnableBreakpoint
    ck on.entries[8].action == caDisableBreakpoint
    ck on.entries[9].action == caDeleteBreakpoint
    ck on.entries[11].action == caDeleteBreakpointsInFile
    ck on.entries[12].action == caDeleteAllBreakpoints
    let elsewhere = editorTextContextMenu("p", 31, breakpoint = lbNone,
                                          anyBreakpoints = true)
    ck elsewhere.labels[8 .. ^1] == @["Add breakpoint",
                                      "Add Inline Breakpoint",
                                      "Delete ALL breakpoints",
                                      "Add tracepoint"]

  test "a call's menu: its children, and Remember Moment (DM-AREQ4)":
    let expanded = callTraceContextMenu(3, hasChildren = true,
                                        expanded = true)
    ck expanded.labels == @[CollapseCallChildrenLabel, RememberMomentLabel]
    ck expanded.entries[0].enabled
    ck expanded.entries[0].action == caToggleCallChildren
    ck expanded.target.index == 3
    ck callTraceContextMenu(3, true, false).labels ==
       @[ExpandCallChildrenLabel, RememberMomentLabel]
    let leaf = callTraceContextMenu(4, false, false)
    ck not leaf.entries[0].enabled and leaf.entries[0].reason.len > 0
    ck leaf.labels == @[ExpandCallChildrenLabel, RememberMomentLabel]
    # Remembering a call's moment is offered on every call, leaf or not.
    ck leaf.entries[1].enabled and leaf.entries[1].action == caRememberMoment
    ck ContextActionOperations[caRememberMoment] == "calltrace.remember-moment"

  test "a Scratchpad entry's menu (DM-AREQ3)":
    let pinned = scratchpadEntryContextMenu(2, hasMoment = true)
    ck pinned.kind == cmkScratchpadEntry
    ck pinned.target.index == 2 and pinned.target.pane == paneScratchpad
    ck pinned.labels == @[JumpToPinnedMomentLabel, RemoveScratchpadEntryLabel]
    ck pinned.entries[0].enabled and
       pinned.entries[0].action == caJumpToPinnedMoment
    let bare = scratchpadEntryContextMenu(0, hasMoment = false)
    ck not bare.entries[0].enabled and bare.entries[0].reason.len > 0
    ck bare.entries[1].enabled
    ck ContextActionOperations[caJumpToPinnedMoment] ==
       "scratchpad.jump-to-moment"

  test "whose moment a scratchpad pin names (DM-AREQ3)":
    # A call argument: the call's; a history entry: its tick (0 included);
    # an inline value read at the stop: none, so the current stop is
    # stamped; a flow value: its own step's tick, at its line.
    let arg = callArgumentContextMenu(4, "left", "2")
    ck arg.target.scratchpadMomentSourceOf() ==
       (ScratchpadMomentOfCall, 4'i64, 0'u64)
    let hist = valueHistoryEntryContextMenu("x", "1", 0)
    ck hist.target.scratchpadMomentSourceOf() ==
       (ScratchpadMomentOfTick, 0'i64, 0'u64)
    let later = valueHistoryEntryContextMenu("x", "1", 77)
    ck later.target.scratchpadMomentSourceOf().tick == 77
    let inline = flowValueContextMenu("a.py", 3, "x", "1", @[("x", "1")])
    ck inline.target.scratchpadMomentSourceOf().behaviour == ""
    ck inline.target.scratchpadMomentPlaceOf() == ("", 0)
    let stepped = flowValueContextMenu("a.py", 3, "x", "1", @[("x", "1")],
                                       tick = 41, hasTick = true)
    ck stepped.target.scratchpadMomentSourceOf() ==
       (ScratchpadMomentOfTick, 0'i64, 41'u64)
    ck stepped.target.scratchpadMomentPlaceOf() == ("a.py", 3)
    ck hist.target.scratchpadMomentPlaceOf() == ("", 0)

  test "an argument's, a variable's and an inline value's menus":
    let a = callArgumentContextMenu(4, "left", "2")
    ck a.labels == @[AddValueToScratchpadLabel]
    ck a.target.expression == "left" and a.target.text == "2" and
       a.target.index == 4
    ck a.target.scratchpadSamplesOf(caAddValueToScratchpad) == @[("left", "2")]
    let v = variablesContextMenu("@Local.EXPRESSION")
    ck v.labels == @["Toggle value history", "Show value origin"]
    ck v.entries[0].enabled and v.entries[1].enabled
    ck v.entries[1].hint == "Ctrl+Shift+O"
    ck v.entries[0].action == caToggleValueHistory
    ck v.target.path == "@Local.EXPRESSION"
    let f = flowValueContextMenu("p", 31, "left", "2",
                                 @[("left", "2"), ("right", "3")])
    ck f.labels == @[JumpToValueLabel, AddValueToScratchpadLabel,
                     AddAllValuesToScratchpadLabel]
    ck f.entries[1].hint == "CTRL+<click on value>"
    ck f.target.scratchpadSamplesOf(caAddAllValuesToScratchpad) ==
      @[("left", "2"), ("right", "3")]
    ck f.target.scratchpadSamplesOf(caAddValueToScratchpad) == @[("left", "2")]
    ck f.target.scratchpadSamplesOf(caCopy).len == 0

  test "a Pixel History entry's menu: Show value origin (K76)":
    let m = pixelHistoryEntryContextMenu(2)
    ck m.kind == cmkPixelHistoryEntry
    ck m.labels == @["Show value origin"]
    # Enabled: a draw with no CPU-side origin answers with its refusal when
    # chosen, rather than greying out the question.
    ck m.entries[0].enabled
    ck m.entries[0].action == caPixelShowValueOrigin
    ck m.target.pane == panePixelHistory and m.target.index == 2
    ck ContextActionOperations[caPixelShowValueOrigin] ==
      "pixel-history.show-value-origin"
    let b = behaviour("K76")
    ck b.target == "Pixel History: row" and cgRightClick in b.gestures
    ck b.terminal == nsDone and b.gpui == nsDone
    ck clickOperationOf("K76") == "context-menu.open"

suite "PLAT-50: an open menu":

  test "it opens on the first enabled entry; Up and Down skip disabled ones":
    var s: ContextMenuState
    ck not s.open
    s.openAt(editorTextContextMenu("p", 5), 10, 20)
    ck s.open and s.anchorRow == 10 and s.anchorCol == 20
    ck s.selected == 0                        # Copy
    s.move(-1)
    ck s.selected == 10                       # wraps to Add tracepoint
    # A menu with a disabled entry between enabled ones (built here: no
    # desktop menu has one now, but the open menu must skip it).
    var mixed: ContextMenuState
    mixed.openAt(ContextMenuModel(entries: @[
      ContextMenuEntry(label: "a", action: caCopy, enabled: false),
      ContextMenuEntry(label: "b", action: caFind, enabled: true),
      ContextMenuEntry(label: "c", action: caCopy, enabled: false),
      ContextMenuEntry(label: "d", action: caFind, enabled: true)]), 0, 0)
    ck mixed.selected == 1                    # the first entry is disabled
    mixed.move(1)
    ck mixed.selected == 3                    # "c" skipped
    mixed.move(1)
    ck mixed.selected == 1                    # wraps, skipping "a"
    var leaf: ContextMenuState
    leaf.openAt(NothingEnabledMenu, 0, 0)
    ck leaf.selected == -1                    # nothing enabled

  test "Home and End: the first and the last ENABLED entry, at every size":
    # They used to be `move(-1000)` / `move(1000)`, which wrap rather than
    # clamp: End from the first entry of a two-entry menu stayed on the first,
    # and Home from its last entry computed index -1 (Nim's `mod` keeps a
    # negative operand's sign) — out of range.
    for n in 1 .. 9:
      var s: ContextMenuState
      var entries: seq[ContextMenuEntry]
      for i in 0 ..< n:
        entries.add ContextMenuEntry(label: $i, action: caCopy, enabled: true)
      s.openAt(ContextMenuModel(entries: entries), 0, 0)
      s.moveToEnd(last = true)
      ck s.selected == n - 1
      s.moveToEnd(last = false)
      ck s.selected == 0
      s.move(-1)
      s.moveToEnd(last = false)
      ck s.selected == 0
    # Disabled entries at both ends are skipped; with none enabled nothing is.
    var mixed: ContextMenuState
    mixed.openAt(ContextMenuModel(entries: @[
      ContextMenuEntry(label: "a", action: caCopy, enabled: false),
      ContextMenuEntry(label: "b", action: caFind, enabled: true),
      ContextMenuEntry(label: "c", action: caCopy, enabled: true),
      ContextMenuEntry(label: "d", action: caFind, enabled: false)]), 0, 0)
    mixed.moveToEnd(last = true)
    ck mixed.selected == 2
    mixed.moveToEnd(last = false)
    ck mixed.selected == 1
    var leaf: ContextMenuState
    leaf.openAt(NothingEnabledMenu, 0, 0)
    leaf.moveToEnd(last = true)
    ck leaf.selected == -1
    var closed: ContextMenuState
    closed.moveToEnd(last = true)             # a closed menu: nothing moves
    ck closed.selected == 0 and not closed.open

  test "choosing: a disabled entry keeps the menu, an enabled one closes it":
    var s: ContextMenuState
    s.openAt(callTraceContextMenu(7, false, false), 3, 4)
    s.hover(0)
    ck s.selected == 0
    let none = s.choose(-1)
    ck not none.chosen and s.open
    ck none.target.index == 7
    ck not s.choose(0).chosen and s.open      # the disabled toggle
    s.openAt(callTraceContextMenu(7, true, true), 3, 4)
    let toggle = s.choose(0)
    ck toggle.chosen and toggle.action == caToggleCallChildren
    ck toggle.target.index == 7 and toggle.target.pane == paneCalltrace
    ck not s.open and s.selected == -1
    ck not s.choose(0).chosen               # closed: nothing to choose
    s.openAt(tabContextMenu(paneState, false), 1, 1)
    let byKey = s.choose(-1)
    ck byKey.chosen and byKey.action == caPinLeft
    s.openAt(tabContextMenu(paneState, false), 1, 1)
    ck not s.choose(99).chosen and s.open
    s.close()
    ck not s.open

suite "PLAT-50: the event log's order (K26)":

  test "a header click orders by its column; again reverses it":
    ck RecordedEventOrder == EventLogOrder(column: elcTick, ascending: true)
    let byOutput = RecordedEventOrder.clickedHeader(elcOutput)
    ck byOutput == EventLogOrder(column: elcOutput, ascending: true)
    ck byOutput.clickedHeader(elcOutput) ==
      EventLogOrder(column: elcOutput, ascending: false)
    ck byOutput.clickedHeader(elcOutput).clickedHeader(elcOutput) == byOutput
    # The tick column, clicked, reverses the recorded order.
    ck RecordedEventOrder.clickedHeader(elcTick) ==
      EventLogOrder(column: elcTick, ascending: false)
    ck byOutput.clickedHeader(elcIndex).ascending

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
