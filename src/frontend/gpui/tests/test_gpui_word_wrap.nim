## test_gpui_word_wrap.nim — soft word wrap in the GPUI window's editor
## (codetracer-pm GUI/Editor-Word-Wrap.md §4.5): what `leaves.renderEditor`
## draws while the shown file wraps, read off the render plan.
##
## Run (needs the real `isonim-gpui` shim, like every suite that imports
## `app/leaves`):
##   nim c -r --path:src/frontend/viewmodel src/frontend/gpui/tests/test_gpui_word_wrap.nim
##
## No mocks: a real surface over real text (`editorSurfaceForProject`), the
## shipped renderer, the shim's own render plan. The window's toggle, its
## menu, its omnibox, the configuration and the remembered state are
## `test_gpui_word_wrap_window.nim`'s, through the shipped binary.

import std/[json, strutils, unittest]
import ../../../common/assertion_tally

import isonim_gpui/renderer
import isonim_gpui/bindings
import gpui/app/leaves
import view_vocabulary/pane_views
import view_vocabulary/editor_surface
import ../../../common/view_vocabulary/layout_questions

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 34
  LongLine = "s = \"alpha bravo charlie delta echo foxtrot golf hotel india " &
             "juliet kilo lima mike november oscar papa quebec romeo sierra tango\""
  Text = "x = 1\n" & LongLine & "\ny = 2\n"
  Pieces = ["s = \"alpha bravo charlie delta echo ",
            "foxtrot golf hotel india juliet kilo ",
            "lima mike november oscar papa quebec ",
            "romeo sierra tango\""]
    ## The scenario's line at 40 columns (editor/word-wrap-*.yaml), broken
    ## after the last blank that fits.

proc surfaceOf(text: string): EditorSurface =
  editorSurfaceForProject("main.py", text, GpuiMedium, false,
                          viewportTop = 1, viewportHeight = 10)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc textOf(n: JsonNode): string =
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  for c in n{"children"}.getElems: result.add textOf(c)

proc draw(surface: EditorSurface; cols: int; viewportPx = 900): JsonNode =
  gpui_reset_tree()
  editorWrapColumns = cols
  var r: GpuiRenderer
  let pane = r.createElement("div")
  discard renderEditor(r, pane, sourcePaneView(GpuiMedium).root, surface,
                       viewportPx, 0)
  editorWrapColumns = 0
  parseJson(renderPlanJson(r, pane))

proc rowsOfLine(plan: JsonNode; line: int): seq[JsonNode] =
  for n in plan.nodesWith(EditorRowAttribute):
    if n.attr(EditorRowAttribute) == $line: result.add n

proc numberOf(row: JsonNode): string =
  for lane in row.nodesWith(GutterLaneAttribute):
    if lane.attr(GutterLaneAttribute) == $grkNumber:
      return lane.textOf.strip
  "<no lane>"

proc codeOf(row: JsonNode): string =
  for c in row.nodesWith(TextRoleAttribute):
    if c.attr(TextRoleAttribute) == $trEditorCode:
      return c.textOf
  ""

suite "a wrapped line in the GPUI editor":
  test "unwrapped, a line is one row and nothing says wrap":
    let plan = draw(surfaceOf(Text), 0)
    ck plan.rowsOfLine(2).len == 1
    ck plan.nodesWith(EditorWrapRowAttribute).len == 0
    ck plan.rowsOfLine(2)[0].codeOf == LongLine

  test "at 40 columns the line is four rows, broken after blanks":
    let plan = draw(surfaceOf(Text), 40)
    let rows = plan.rowsOfLine(2)
    ck rows.len == 4
    for k in 0 ..< 4:
      ck rows[k].attr(EditorWrapRowAttribute) == $k & "/4"
      ck rows[k].codeOf == Pieces[k]
    ck rows[1].attr(EditorWrapStartAttribute) == $Pieces[0].len
    # The short lines stay one row each.
    ck plan.rowsOfLine(1).len == 1
    ck plan.rowsOfLine(3).len == 1

  test "the number is on the first row only":
    let rows = draw(surfaceOf(Text), 40).rowsOfLine(2)
    ck rows[0].numberOf == "2"
    for k in 1 ..< 4:
      ck rows[k].numberOf == ""

  test "the caret is drawn on the row that holds its column":
    var s = surfaceOf(Text)
    s.caretLine = 2
    s.caretColumn = Pieces[0].len + 6       # inside "foxtrot"
    let plan = draw(s, 40)
    let carets = plan.nodesWith(EditorCaretAttribute)
    ck carets.len == 1
    let rows = plan.rowsOfLine(2)
    ck rows[1].nodesWith(EditorCaretAttribute).len == 1
    ck rows[0].nodesWith(EditorCaretAttribute).len == 0
    # 5 columns into the second row.
    ck carets[0]{"styles"}{"left"}.getStr.startsWith(
      formatFloat(5.0 * EditorColumnPx, ffDecimal, 1))

  test "a selection across a break is drawn on each row it covers":
    var s = surfaceOf(Text)
    s.selection = @[(line: 2, fromColumn: 30, toColumn: 50)]
    let rows = draw(s, 40).rowsOfLine(2)
    ck rows[0].nodesWith(EditorSelectionAttribute).len == 1
    ck rows[1].nodesWith(EditorSelectionAttribute).len == 1
    ck rows[2].nodesWith(EditorSelectionAttribute).len == 0
    ck rows[0].nodesWith(EditorSelectionAttribute)[0].attr(
      EditorSelectionAttribute) == "2:30-" & $(Pieces[0].len + 1)
    ck rows[1].nodesWith(EditorSelectionAttribute)[0].attr(
      EditorSelectionAttribute) == "2:" & $(Pieces[0].len + 1) & "-50"

  test "a wrapped editor has no horizontal bar however long the line":
    proc bars(plan: JsonNode): int =
      for n in plan.nodesWith(EditorScrollbarAttribute):
        if n.attr(EditorScrollbarAttribute) == "horizontal": inc result
    ck draw(surfaceOf(Text), 0, viewportPx = 400).bars == 1
    ck draw(surfaceOf(Text), 20, viewportPx = 400).bars == 0

  test "the window's rows leave out lines above so the caret's row shows":
    var s = surfaceOf(LongLine & "\n" & LongLine & "\n" & LongLine & "\nz\n")
    s.caretLine = 4
    s.caretColumn = 1
    let all = wrappedEditorRows(s, 40, paneRows = 100)
    ck all.len == 13
    let fit = wrappedEditorRows(s, 40, paneRows = 6)
    # Two whole lines left out: line 3's four rows and line 4's one fit.
    ck fit[0].line == 3
    ck fit[^1].line == 4
    ck fit.len == 5

whenEveryTestRan "the declared count was reached":
  check CHECKS == ExpectedAssertions
