## Headless ViewModel test — the editor's Debug-mode context menu offers every
## line motion, and every hint is the live keymap router's chord
## (`GUI/Core-Panes/Editor-Pane.md` DM-AREQ5).
##
## Milestone DM-M4 (`codetracer-pm`
## `milestones/Debugger-Motions-And-Async-Continuations.milestones.org`),
## verification `test_editor_context_menu_line_motions_and_live_shortcuts`.
##
## ## What is measured
##
##   1. The Debug-mode editor menu (`pane_clicks.editorTextContextMenu`, whose
##      line motions are `editor_line_motions.editorLineMotionEntries` — the
##      descriptor the desktop's `ui/editor.createContextMenuItems` builds its
##      items from too) offers every required line motion.
##   2. At least 8 of its entries carry a NON-EMPTY chord, and EVERY hint is
##      exactly what a real `KeymapRouter` answers for the entry's operation
##      beside the pointer gesture `Editor-Pane.md` § "The in-app
##      documentation of these gestures" lists for it (`hintsAreTheRouters`,
##      against this file's own copy of that table, `SpecGestures`) — under
##      the default CUA base, under each other base for the reverse motion,
##      and under a user `keybindings.json`. An operation no key reaches
##      shows no chord at all, and a menu with no router shows only the
##      gestures.
##   3. Overriding a shortcut changes the very next menu's hint.
##   4. Reverse Run to Cursor through `HeadlessDebugSession`, against a REAL
##      `replay-server` over a recorded loop, lands on the LATEST earlier
##      visit of the line (not the first), and — from the middle of the
##      trace, with earlier steps behind it — refuses a line the recording
##      reaches only later (the session stays where it was), while Run to
##      Cursor reaches that same line (the refusal is the direction's).
##
## ## Negative controls (live, same predicates)
##
## `hasEveryLineMotion` and `hintsAreTheRouters` are the ONE predicates the
## rule and the controls call (Verification-Harness-Traps.md: "one
## predicate, one function"). The controls feed them a menu with "Reverse
## Run to Cursor" dropped, a menu whose Run to Cursor hint is the old
## literal `"CTRL+F10"`, and a menu whose gestures were dropped (the chords
## alone), and require all three to answer false.
##
## ## Mutation arms (each must turn this suite RED)
##
##   * `-d:dmM4FalsifyHardcodedRunToCursorHint` — the descriptor spells
##     Run to Cursor's hint `"CTRL+F10"` instead of asking the router.
##   * `-d:dmM4FalsifyOmitReverseRunToCursor` — the descriptor leaves
##     "Reverse Run to Cursor" out.
##   * `-d:dmM4FalsifyDropGestureHints` — `editorMenuHint` shows the chord
##     alone, dropping the documented pointer gestures.
##
## `src/frontend/viewmodel/tests/run-dm-m3-m4-mutations.py` runs them.
##
## Compile + run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_context_menu_line_motions_vm.nim
##
## Required environment for the real-engine case: `REPLAY_SERVER_BIN`, or a
## replay-server at one of the standard checkout locations
## (`src/common/replay_server_path`), and the Python recorder
## (`loop_recording_fixture`). A missing engine or recorder FAILS; nothing
## skips.

import std/[os, sequtils, strutils, unittest]

import ../../../headless_app/pane_clicks
import ../../keymap/[base_keymaps, context_keys, editing_keymap, keymap_router,
                     scope_path, user_keymap]
import ../../headless_session
import ../../../../common/replay_server_path
import ./loop_recording_fixture

# ---------------------------------------------------------------------------
# The router a front-end asks, where the editor of a replay holds the focus
# ---------------------------------------------------------------------------

proc editorScope(): ScopePath =
  ## The focus chain of a front-end whose read-only replay editor is focused.
  @[element(ekWindow, "window"), pane("editor"), element(ekEditor, "editor")]

proc debugFacts(): SessionFacts =
  SessionFacts(product: pmDebug, replayLoaded: true,
               editor: EditorFacts(readOnly: true))

proc chordOfRouter(router: ref KeymapRouter): ChordOf =
  ## The `ChordOf` a front-end hands the menu: its live router's answer.
  result = proc(operation: string): string =
    router[].chordFor(operation, debugFacts(), editorScope(), nmNormal, "")

proc newRouter(base: BaseKeymap; user = ""): ref KeymapRouter =
  new(result)
  result[] = initKeymapRouter(base, KeyDelivery(frontEnd: feDesktop))
  if user.len > 0:
    let parsed = parseUserKeymap(user)
    doAssert parsed.errors.len == 0, $parsed.errors
    result[].applyUserKeymap(parsed)

const
  RequiredMotions = [caJumpToLine, caRunToCursor, caReverseRunToCursor,
                     caJumpToCall, caJumpForwardToCall, caJumpBackwardToCall,
                     caJumpToValueOrigin, caAddBreakpoint,
                     caToggleInlineBreakpoint, caAddTracepoint]
    ## DM-AREQ5's list: the three line motions, the three call motions (on a
    ## callable), Jump to Value Origin (on an inspectable symbol), and the
    ## line's breakpoint, inline breakpoint and tracepoint toggles.

const SpecGestures: array[ContextAction, string] = block:
  ## `Editor-Pane.md` § "The in-app documentation of these gestures", copied
  ## here rather than read from `editorGestureOf`, so a descriptor that drops
  ## or rewrites a gesture disagrees with the spec this test holds it to.
  var g: array[ContextAction, string]
  g[caAddBreakpoint] = "<click left of the line number>"
  g[caDeleteBreakpoint] = "<click on the red dot>"
  g[caJumpToLine] = "<Middle click on line>, CTRL+<click on line>"
  g[caJumpToCall] = "CTRL+ALT+<click function name>"
  g[caAddTracepoint] = "Enter<on line>"
  g

proc menuAt(chordOf: ChordOf): ContextMenuModel =
  ## The Debug-mode menu at column 19 of `total = apply(left) + 1`: on the
  ## inspectable symbol `left`.
  let text = "    total = apply(left) + 1"
  let column = 19
  let (token, tokenError) = callTokenAt(text, column)
  editorTextContextMenu("/rec/main.py", 31, lineText = text, column = column,
                        token = token, tokenError = tokenError,
                        symbol = valueSymbolAt(text, column),
                        chordOf = chordOf)

# ---------------------------------------------------------------------------
# THE predicates (rule and negative control both call these)
# ---------------------------------------------------------------------------

proc hasEveryLineMotion(m: ContextMenuModel): bool =
  ## Every DM-AREQ5 motion is an entry of `m`.
  for action in RequiredMotions:
    if not m.entries.anyIt(it.action == action):
      checkpoint("missing line motion: " & $action)
      return false
  true

proc expectedHint(action: ContextAction; chordOf: ChordOf): string =
  ## The router's chord (none without a router) beside the spec's gesture.
  let chord =
    if chordOf.isNil: "" else: chordOf(editorHintOperationOf(action))
  if chord.len == 0: SpecGestures[action]
  elif SpecGestures[action].len == 0: chord
  else: chord & " · " & SpecGestures[action]

proc hintsAreTheRouters(m: ContextMenuModel; chordOf: ChordOf): bool =
  ## Every entry's hint is exactly the router's chord for its operation
  ## beside the spec's gesture for it — so a spelled literal, a stale chord,
  ## a chord on an unbound operation or a dropped gesture all answer false.
  for e in m.entries:
    let expected = expectedHint(e.action, chordOf)
    if e.hint != expected:
      checkpoint("entry " & e.label & " hints '" & e.hint &
                 "', the router says '" & expected & "'")
      return false
  true

proc boundCount(m: ContextMenuModel): int =
  ## The entries whose hint carries a CHORD (the gesture stripped off).
  m.entries.countIt(it.hint.len > 0 and it.hint != SpecGestures[it.action])

proc entryOf(m: ContextMenuModel; action: ContextAction): ContextMenuEntry =
  for e in m.entries:
    if e.action == action:
      return e
  ContextMenuEntry(label: "<absent>", action: caNone)

suite "DM-M4: the editor menu's line motions and live shortcut hints":

  test "every line motion, every hint the router's (default CUA)":
    let router = newRouter(bkCua)
    let chordOf = chordOfRouter(router)
    let m = menuAt(chordOf)
    echo "  MEASURED menu: ", m.entries.mapIt(it.label & " [" & it.hint & "]").join(" | ")
    check m.hasEveryLineMotion()
    check m.hintsAreTheRouters(chordOf)
    let bound = m.boundCount()
    echo "  MEASURED bound entries: ", bound
    check bound >= 8
    check m.entryOf(caRunToCursor).hint == "Ctrl+F10"
    check m.entryOf(caReverseRunToCursor).hint == "Ctrl+Shift+F10"
    check m.entryOf(caReverseRunToCursor).label == ReverseRunToCursorLabel
    check m.entryOf(caJumpToValueOrigin).hint == "Ctrl+Shift+O"
    check m.target.expression == "left"
    # No bogus hint: an operation no key reaches shows none.
    check chordOf("debugger.jump-forward-to-call") == ""
    check m.entryOf(caJumpForwardToCall).hint == ""
    # The documented gestures stay beside the chords (Editor-Pane.md § "The
    # in-app documentation of these gestures").
    echo "  MEASURED gesture hints: Add breakpoint [",
         m.entryOf(caAddBreakpoint).hint, "], Jump to line [",
         m.entryOf(caJumpToLine).hint, "], Jump to call [",
         m.entryOf(caJumpToCall).hint, "], Add tracepoint [",
         m.entryOf(caAddTracepoint).hint, "]"
    check m.entryOf(caAddBreakpoint).hint ==
      "F9 · <click left of the line number>"
    check m.entryOf(caJumpToCall).hint.endsWith(
      "CTRL+ALT+<click function name>")
    check m.entryOf(caJumpToLine).hint.endsWith(
      "<Middle click on line>, CTRL+<click on line>")
    check m.entryOf(caAddTracepoint).hint.endsWith("Enter<on line>")
    let onBreakpoint = editorTextContextMenu("/rec/main.py", 31,
                                             breakpoint = lbEnabled,
                                             chordOf = chordOf)
    check onBreakpoint.entryOf(caDeleteBreakpoint).hint ==
      "F9 · <click on the red dot>"
    check onBreakpoint.hintsAreTheRouters(chordOf)
    # The motions are in the descriptor's order, contiguous.
    let labels = m.entries.mapIt(it.label)
    let at = labels.find(JumpToLineLabel)
    check at >= 0
    check labels[at .. at + 2] ==
      @[JumpToLineLabel, RunToCursorLabel, ReverseRunToCursorLabel]

  test "Reverse Run to Cursor is bound in every base":
    for base in [bkCua, bkEmacs, bkVim, bkKakoune]:
      let router = newRouter(base)
      let chord = router[].chordFor("debugger.reverse-run-to-cursor",
                                    debugFacts(), editorScope(), nmNormal, "")
      echo "  MEASURED ", base, ": reverse-run-to-cursor = '", chord,
           "', run-to-cursor = '",
           router[].chordFor("debugger.run-to-cursor", debugFacts(),
                             editorScope(), nmNormal, ""), "'"
      check chord.len > 0
      let m = menuAt(chordOfRouter(router))
      check m.hintsAreTheRouters(chordOfRouter(router))
      check m.entryOf(caReverseRunToCursor).hint == chord

  test "a keybindings.json override changes the next menu's hint":
    let router = newRouter(bkCua)
    let chordOf = chordOfRouter(router)
    check menuAt(chordOf).entryOf(caRunToCursor).hint == "Ctrl+F10"
    let parsed = parseUserKeymap("""[
      {"key": "Ctrl+Alt+R", "command": "debugger.run-to-cursor",
       "when": "editorFocus"},
      {"key": "Ctrl+Alt+Shift+R", "command": "debugger.reverse-run-to-cursor",
       "when": "editorFocus"}
    ]""")
    check parsed.errors.len == 0
    router[].applyUserKeymap(parsed)
    let m = menuAt(chordOf)
    echo "  MEASURED after override: Run to Cursor [",
         m.entryOf(caRunToCursor).hint, "], Reverse Run to Cursor [",
         m.entryOf(caReverseRunToCursor).hint, "]"
    check m.entryOf(caRunToCursor).hint.toLowerAscii == "ctrl+alt+r"
    # The display form is the router's canonical modifier order.
    check m.entryOf(caReverseRunToCursor).hint == "Ctrl+Shift+Alt+R"
    check m.hintsAreTheRouters(chordOf)
    check m.boundCount() >= 8
    # The chord the menu shows is the one that runs it.
    let routed = router[].route(debugFacts(), editorScope(), nmNormal,
                                "Ctrl+Alt+r", 1000'i64)
    check routed.kind == erOperation
    check routed.operation == "debugger.run-to-cursor"

  test "negative control: a literal hint or a missing motion is caught":
    let router = newRouter(bkCua)
    let chordOf = chordOfRouter(router)
    let good = menuAt(chordOf)
    require good.hasEveryLineMotion()
    require good.hintsAreTheRouters(chordOf)
    # The old literal: what `pane_clicks` and `ui/editor` spelled before.
    var literal = good
    for e in literal.entries.mitems:
      if e.action == caRunToCursor:
        e.hint = "CTRL+F10"
    check not literal.hintsAreTheRouters(chordOf)
    # Reverse Run to Cursor left out.
    var missing = good
    missing.entries = good.entries.filterIt(it.action != caReverseRunToCursor)
    check not missing.hasEveryLineMotion()
    # The gestures dropped (the first DM-M4 cut): the chords alone.
    var chordsOnly = good
    for e in chordsOnly.entries.mitems:
      e.hint = chordOf(editorHintOperationOf(e.action))
    check not chordsOnly.hintsAreTheRouters(chordOf)
    # A menu built with no router shows no chord — not a literal — but
    # still documents the gestures.
    let bare = menuAt(nil)
    check bare.boundCount() == 0
    check bare.hintsAreTheRouters(nil)
    check bare.entryOf(caAddBreakpoint).hint ==
      "<click left of the line number>"

  test "the symbol and callee rules":
    check valueSymbolAt("    total = apply(left) + 1", 19) == "left"
    check valueSymbolAt("    total = apply(left) + 1", 8) == "total"
    # A callee names code, a number has no origin, a keyword is no value,
    # and an operator is no word.
    check valueSymbolAt("    total = apply(left) + 1", 14) == ""
    check valueSymbolAt("    total = apply(left) + 1", 27) == ""
    check valueSymbolAt("    total = apply(left) + 1", 11) == ""
    check valueSymbolAt("    return left + right", 6) == ""
    check valueSymbolAt("", 1) == ""
    # No symbol under the pointer: no "Jump to Value Origin" entry.
    let plain = editorTextContextMenu("p", 1, lineText = "    return x",
                                      column = 6,
                                      symbol = valueSymbolAt("    return x", 6))
    check not plain.entries.anyIt(it.action == caJumpToValueOrigin)
    check lineJumpBehaviourOf(caReverseRunToCursor) == "backward"
    check lineJumpBehaviourOf(caRunToCursor) == "forward"
    check lineJumpBehaviourOf(caJumpToLine) == "smart"
    check lineJumpBehaviourOfOperation("debugger.reverse-run-to-cursor") ==
      "backward"

# ---------------------------------------------------------------------------
# (4) Reverse Run to Cursor against a real engine
# ---------------------------------------------------------------------------

proc findReplayServer(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

suite "DM-M4: Reverse Run to Cursor moves only backward (real replay-server)":

  test "test_editor_context_menu_line_motions_and_live_shortcuts":
    # A loop line visited nine times, so "backward" has a LATEST earlier
    # visit to land on, distinct from the first one (`recordLoopProgram`).
    let trace = recordLoopProgram()
    defer: removeDir(trace.parentDir)
    let s = newHeadlessDebugSession(trace, findReplayServer())
    defer: s.close()
    # Self-calibrating: every visit of the recorded file, read by stepping
    # from the start — nothing hardcoded but the program's own lines.
    let startTick = s.getCurrentRRTicks()
    var visits: seq[tuple[line: int; tick: uint64]] = @[]
    var file = ""
    for _ in 0 ..< 60:
      s.stepIn()   # into `accumulate`: every line it runs, in order
      if s.getCurrentFile().endsWith(LoopSourceName):
        file = s.getCurrentFile()
        visits.add (s.getCurrentLine(), s.getCurrentRRTicks())
      if s.getCurrentLine() == LoopReturnLine:
        break
    require file.len > 0
    echo "  MEASURED start tick ", startTick, "; visits ", visits

    # MID-TRACE: the 4th visit of the loop body, with earlier visits of it
    # (three) and of everything before it.
    var bodyVisits: seq[uint64] = @[]
    for v in visits:
      if v.line == LoopBodyLine: bodyVisits.add v.tick
    require bodyVisits.len >= 5
    s.gotoTick(bodyVisits[3])
    let here = s.getCurrentRRTicks()
    require here == bodyVisits[3] and s.getCurrentLine() == LoopBodyLine

    # --- Backward to the loop body: the LATEST earlier visit -------------
    var expected = 0'u64
    var earlierCount = 0
    for v in visits:
      if v.line == LoopBodyLine and v.tick < here:
        expected = max(expected, v.tick)
        inc earlierCount
    require earlierCount >= 2   # the latest and the first differ
    require expected != bodyVisits[0]
    s.sourceLineJump(file, LoopBodyLine,
                     lineJumpBehaviourOf(caReverseRunToCursor))
    let landed = s.getCurrentRRTicks()
    echo "  MEASURED reverse to line ", LoopBodyLine, ": tick ", here, " -> ",
         landed, " (latest earlier visit ", expected, ", first ",
         bodyVisits[0], ")"
    check s.getCurrentLine() == LoopBodyLine
    check landed == expected
    check landed < here

    # --- MID-TRACE refusal: a line first visited strictly LATER ----------
    s.gotoTick(here)
    require s.getCurrentRRTicks() == here
    var firstReturn = high(uint64)
    for v in visits:
      if v.line == LoopReturnLine: firstReturn = min(firstReturn, v.tick)
    require firstReturn != high(uint64) and firstReturn > here
    require visits.anyIt(it.tick < here)   # earlier steps exist
    var refused = false
    try:
      s.sourceLineJump(file, LoopReturnLine,
                       lineJumpBehaviourOf(caReverseRunToCursor))
    except CatchableError as e:
      refused = true
      echo "  MEASURED reverse from tick ", here, " to line ", LoopReturnLine,
           " (first visited at ", firstReturn, "): refused (", e.msg, ")"
    check refused
    check s.getCurrentRRTicks() == here

    # --- Control: the same line IS reachable — forward -------------------
    s.sourceLineJump(file, LoopReturnLine, lineJumpBehaviourOf(caRunToCursor))
    echo "  MEASURED run to line ", LoopReturnLine, ": tick ", here, " -> ",
         s.getCurrentRRTicks()
    check s.getCurrentLine() == LoopReturnLine
    check s.getCurrentRRTicks() == firstReturn
