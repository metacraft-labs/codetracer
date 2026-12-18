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
##   2. At least 8 of its entries carry a NON-EMPTY hint, and EVERY hint is
##      exactly what a real `KeymapRouter` answers for the entry's operation
##      (`hintsAreTheRouters`) — under the default CUA base, under each other
##      base for the reverse motion, and under a user `keybindings.json`.
##      An operation no key reaches shows no hint at all.
##   3. Overriding a shortcut changes the very next menu's hint.
##   4. Reverse Run to Cursor through `HeadlessDebugSession`, against a REAL
##      `replay-server`, moves only backward, and refuses a line the
##      recording reaches only later (the session stays where it was), while
##      Run to Cursor reaches that same line (the line is reachable — the
##      refusal is the direction's).
##
## ## Negative controls (live, same predicates)
##
## `hasEveryLineMotion` and `hintsAreTheRouters` are the ONE predicates the
## rule and the controls call (Verification-Harness-Traps.md: "one
## predicate, one function"). The controls feed them a menu with "Reverse
## Run to Cursor" dropped, and a menu whose Run to Cursor hint is the old
## literal `"CTRL+F10"`, and require both to answer false.
##
## ## Mutation arms (each must turn this suite RED)
##
##   * `-d:dmM4FalsifyHardcodedRunToCursorHint` — the descriptor spells
##     Run to Cursor's hint `"CTRL+F10"` instead of asking the router.
##   * `-d:dmM4FalsifyOmitReverseRunToCursor` — the descriptor leaves
##     "Reverse Run to Cursor" out.
##
## Compile + run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_context_menu_line_motions_vm.nim
##
## Required environment for the real-engine case: `REPLAY_SERVER_BIN`, or a
## replay-server at one of the standard checkout locations
## (`src/common/replay_server_path`). The trace is the in-repo
## `src/db-backend/trace` fixture. A missing engine FAILS; nothing skips.

import std/[os, sequtils, strutils, unittest]

import ../../../headless_app/pane_clicks
import ../../keymap/[base_keymaps, context_keys, editing_keymap, keymap_router,
                     scope_path, user_keymap]
import ../../headless_session
import ../../../../common/replay_server_path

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

proc hintsAreTheRouters(m: ContextMenuModel; chordOf: ChordOf): bool =
  ## Every entry's hint is exactly the router's chord for its operation —
  ## so a spelled literal, a stale chord or a hint on an unbound operation
  ## all answer false.
  for e in m.entries:
    let expected = chordOf(editorHintOperationOf(e.action))
    if e.hint != expected:
      checkpoint("entry " & e.label & " hints '" & e.hint &
                 "', the router says '" & expected & "'")
      return false
  true

proc boundCount(m: ContextMenuModel): int =
  m.entries.countIt(it.hint.len > 0)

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
    # A menu built with no router hints nothing — not a literal.
    check menuAt(nil).boundCount() == 0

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

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if dirExists(dir / "src" / "db-backend") and
       dirExists(dir / "src" / "frontend"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate codetracer repo root from " & currentSourcePath())

proc findReplayServer(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

proc tracePath(): string =
  let p = repoRoot() / "src" / "db-backend" / "trace"
  if not fileExists(p / "trace.ct"):
    raise newException(IOError, "missing trace fixture at " & p)
  p

suite "DM-M4: Reverse Run to Cursor moves only backward (real replay-server)":

  test "test_editor_context_menu_line_motions_and_live_shortcuts":
    let s = newHeadlessDebugSession(tracePath(), findReplayServer())
    defer: s.close()
    let file = s.getCurrentFile()
    let startTick = s.getCurrentRRTicks()
    let startLine = s.getCurrentLine()
    require file.len > 0
    # Self-calibrating: the lines the recording visits after the start, in
    # order, read by stepping — nothing hardcoded.
    var visits: seq[tuple[line: int; tick: uint64]] = @[]
    for _ in 0 ..< 8:
      s.stepForward()
      if s.getCurrentFile() == file:
        visits.add (s.getCurrentLine(), s.getCurrentRRTicks())
    require visits.len >= 3
    echo "  MEASURED start ", file, ":", startLine, " tick ", startTick,
         "; visits ", visits

    # --- Backward to a line visited earlier: lands there, EARLIER ----------
    let here = s.getCurrentRRTicks()
    let earlier = visits[1]
    require earlier.tick < here
    s.sourceLineJump(file, earlier.line, lineJumpBehaviourOf(caReverseRunToCursor))
    let landed = s.getCurrentRRTicks()
    echo "  MEASURED reverse to line ", earlier.line, ": tick ", here, " -> ",
         landed, " line ", s.getCurrentLine()
    check s.getCurrentLine() == earlier.line
    check landed < here

    # --- A line reached only LATER: refused, the session unmoved ----------
    # Back to the start, before every visit; pick a line first visited after
    # it and never at or before it.
    s.gotoTick(startTick)
    require s.getCurrentRRTicks() == startTick
    var forwardOnly = -1
    for v in visits:
      if v.line != startLine and v.tick > startTick:
        forwardOnly = v.line
        break
    require forwardOnly > 0
    var refused = false
    try:
      s.sourceLineJump(file, forwardOnly,
                       lineJumpBehaviourOf(caReverseRunToCursor))
    except CatchableError as e:
      refused = true
      echo "  MEASURED reverse to forward-only line ", forwardOnly,
           ": refused (", e.msg, ")"
    check refused
    check s.getCurrentRRTicks() == startTick

    # --- Control: the same line IS reachable — forward -------------------
    s.sourceLineJump(file, forwardOnly, lineJumpBehaviourOf(caRunToCursor))
    echo "  MEASURED run to forward-only line ", forwardOnly, ": tick ",
         startTick, " -> ", s.getCurrentRRTicks()
    check s.getCurrentLine() == forwardOnly
    check s.getCurrentRRTicks() > startTick
