## test_editor_option_parameters.nim — the editing core takes the undo
## grouping window and the indent unit as PARAMETERS, and CodeTracer's
## ViewModel (`editing_core`, from `viewmodels/editor_settings`) passes its
## own values for them.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_option_parameters.nim
##
## THE DEFECT THIS HOLDS FIXED. The window (`history.NewGroupDelayMs`) and the
## indent unit (`editor_state.DefaultIndentUnit`) were values the core decided:
## `initEditorState` built every state's history at the core's window, nothing
## in `editing_core` could hand a document either value, and the settings
## value's defaults were the core's constants, so a change to a core default
## would have moved CodeTracer's behaviour with it. A reusable core keeps a
## named default only as a convenience for a caller with no opinion;
## CodeTracer states its own.
##
## Every case drives the real core and the real editing path — operations,
## the keymap, the history — with the clock supplied by the test (fake time by
## construction). Each window is asserted one millisecond inside it and AT it,
## the only placement that tells a window of N from one of N +/- 1. The values
## chosen differ from the core's defaults, so a path that ignored the
## parameter and fell back to a default would be seen.

import std/unittest

import ../../editing_core
import ../../viewmodels/editor_settings
import ../../editor/[editor_state, history, operations]

const
  CustomWindowMs = 1500'i64
    ## Wider than the core's default, so two keystrokes the default would
    ## split are grouped only if the parameter reached the history.
  CustomUnit = "\t"
    ## Not the core's default unit (four spaces).

proc typedTwice(d: var EditingDocument; gapMs: int64): string =
  ## Type `a` then `b` at the top of `d`, `gapMs` apart, through the keymap
  ## path a front end uses; then undo once. Returns the text after the undo:
  ## the original text when the two keys were ONE undo step.
  d.moveCaretTo(0, 0)
  discard d.applyKey(d.editScopeOf, "a", 10_000)
  discard d.applyKey(d.editScopeOf, "b", 10_000 + gapMs)
  doAssert d.text == "abx\n", "the keys did not type: " & d.text
  discard d.applyNamed("undo", OpArgs(), 10_000 + gapMs)
  d.text

suite "the core takes the undo grouping window as a history config":

  test "a history is built with the window its consumer passes":
    let h = initHistory(HistoryConfig(groupDelayMs: CustomWindowMs))
    check h.groupDelayOf == CustomWindowMs
    check h.groupDelayMs == CustomWindowMs

  test "the core keeps a named default for a caller that passes none":
    check DefaultHistoryConfig.groupDelayMs == NewGroupDelayMs
    check initHistory().groupDelayOf == DefaultHistoryConfig.groupDelayMs
    check initHistory(DefaultHistoryConfig) == initHistory()

  test "a state is built with the window and the unit its consumer passes":
    let st = initEditorState("x\n", indentUnit = CustomUnit,
                             historyConfig = HistoryConfig(
                               groupDelayMs: CustomWindowMs))
    check st.indentUnit == CustomUnit
    check st.history.groupDelayOf == CustomWindowMs
    # The defaults: the core's named ones, and nothing else.
    let plain = initEditorState("x\n")
    check plain.indentUnit == DefaultIndentUnit
    check plain.history.groupDelayOf == DefaultHistoryConfig.groupDelayMs

  test "the state's window decides grouping, one ms inside it and at it":
    proc undoneTo(gapMs: int64): string =
      var st = initEditorState("x\n", historyConfig = HistoryConfig(
        groupDelayMs: CustomWindowMs))
      st.mode = emInsert
      let typedA = applyOperation(st, "insert-text", OpArgs(text: "a"),
                                  terminalWrapSettings(), 10, 10_000)
      let typedB = applyOperation(typedA.state, "insert-text",
                                  OpArgs(text: "b"), terminalWrapSettings(),
                                  10, 10_000 + gapMs)
      doAssert typedB.state.doc == "abx\n", typedB.state.doc
      applyOperation(typedB.state, "undo", OpArgs(), terminalWrapSettings(),
                     10, 10_000 + gapMs).state.doc
    check undoneTo(CustomWindowMs - 1) == "x\n"   # one step: both keys
    check undoneTo(CustomWindowMs) == "ax\n"      # two steps: only `b`

  test "the state's indent unit is what an indent inserts":
    var st = initEditorState("x\n", indentUnit = CustomUnit)
    st.mode = emInsert
    let r = applyOperation(st, "insert-tab", OpArgs(),
                           terminalWrapSettings(), 10, 1_000)
    check r.state.doc == CustomUnit & "x\n"

suite "CodeTracer's ViewModel passes its own values":

  test "CodeTracer's defaults are its own named values, at today's values":
    # The ViewModel's constants, not the core's: these are what CodeTracer
    # runs at whatever the core's convenience defaults become.
    check DefaultEditorIndentUnit == "    "
    check DefaultUndoGroupDelayMs == 500'i64
    let s = defaultEditorSettings()
    check s.indentUnit == DefaultEditorIndentUnit
    check s.undoGroupDelayMs == DefaultUndoGroupDelayMs
    check s.historyConfigOf ==
          HistoryConfig(groupDelayMs: DefaultUndoGroupDelayMs)

  test "a document opens at CodeTracer's settings when none are given":
    let d = initEditingDocument("a.txt", "x\n")
    check d.state.indentUnit == DefaultEditorIndentUnit
    check d.state.history.groupDelayOf == DefaultUndoGroupDelayMs

  test "a document opens at the settings its front end passes":
    var s = defaultEditorSettings()
    s.indentUnit = CustomUnit
    s.undoGroupDelayMs = CustomWindowMs
    let d = initEditingDocument("a.txt", "x\n", editorSettings = s)
    check d.state.indentUnit == CustomUnit
    check d.state.history.groupDelayOf == CustomWindowMs

  test "a front end's window decides grouping on its typing path":
    var s = defaultEditorSettings()
    s.undoGroupDelayMs = CustomWindowMs
    var inside = initEditingDocument("a.txt", "x\n", editorSettings = s)
    check typedTwice(inside, CustomWindowMs - 1) == "x\n"
    var at = initEditingDocument("a.txt", "x\n", editorSettings = s)
    check typedTwice(at, CustomWindowMs) == "ax\n"
    # The same gap at CodeTracer's default window splits: the parameter, not
    # the gap, made the difference above.
    var byDefault = initEditingDocument("a.txt", "x\n")
    check typedTwice(byDefault, CustomWindowMs - 1) == "ax\n"

  test "a front end's indent unit is what Tab inserts on its typing path":
    var s = defaultEditorSettings()
    s.indentUnit = CustomUnit
    var d = initEditingDocument("a.txt", "x\n", editorSettings = s)
    d.moveCaretTo(0, 0)
    discard d.applyNamed("insert-tab", OpArgs(), 1_000)
    check d.text == CustomUnit & "x\n"
