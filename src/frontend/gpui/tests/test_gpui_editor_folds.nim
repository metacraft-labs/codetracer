## test_gpui_editor_folds.nim — a folded block in the GPUI window's editor:
## what `leaves.renderEditor` draws for a document whose block the core's
## `fold` operation folded, read off the render plan.
##
## Run (needs the real `isonim-gpui` shim, like every suite that imports
## `app/leaves`):
##   nim c -r --path:src/frontend/viewmodel src/frontend/gpui/tests/test_gpui_editor_folds.nim
##
## No mocks: a real editing document folded by the core's own `fold`
## operation, the shared surface (`editorSurfaceForDocument`, whose folds are
## `editor_surface.foldsOf`, the desktop's rule), the shipped renderer and the
## shim's own render plan. WHICH lines a fold hides, on every front end, is
## `test_editor_front_end_differential`'s question; this suite asks what GPUI
## DRAWS for them, against what the desktop's shared editor draws: no row for
## a hidden line, the collapsed chevron on the folded head, and the ` ⋯ `
## ellipsis after the head's text (`inline-folded`).

import std/[json, strutils, unittest]
import ../../../common/assertion_tally

import isonim_gpui/renderer
import isonim_gpui/bindings
import codetracer_embed
import gpui/app/leaves
import view_vocabulary/pane_views
import view_vocabulary/editor_surface

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 31
  FoldSource = "def outer():\n    a = 1\n    if a:\n        b = 2\n" &
               "    return a\nprint(outer())\n"
    ## An indented block with a nested one, seven buffer lines (the trailing
    ## newline ends in an empty one): `def outer():` (line 1) opens lines
    ## 2-5, `    if a:` (line 3) opens line 4.
  LongHeadSource = "def outer(alpha, bravo, charlie, delta, echo):\n" &
                   "    return alpha\nprint(outer(1, 2, 3, 4, 5))\n"
    ## A head long enough to wrap at 20 columns, over a one-line block.

proc foldedAt(text: string; heads: openArray[int]): EditingDocument =
  ## `text` with the blocks the 1-based `heads` open folded, in that order,
  ## each by the core's `fold` operation with the caret on its head, and the
  ## caret back on line 1 (a head, never inside a fold) afterwards.
  result = initEditingDocument("fold.py", text)
  for h in heads:
    result.moveCaretTo(h - 1, 0)
    discard result.applyNamed("fold", OpArgs(), 1_000)
  result.moveCaretTo(0, 0)

proc attr(n: JsonNode; name: string): string =
  if not n.isNil and n{"attributes"}.kind == JObject:
    n["attributes"]{name}.getStr
  else: ""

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

proc draw(d: EditingDocument; cols = 0): JsonNode =
  ## The render plan of `d`'s whole surface, wrapped at `cols` (0: unwrapped).
  let surface = editorSurfaceForDocument(d, GpuiMedium, mutableHere = true)
  gpui_reset_tree()
  editorWrapColumns = cols
  var r: GpuiRenderer
  let pane = r.createElement("div")
  discard renderEditor(r, pane, sourcePaneView(GpuiMedium).root, surface,
                       900, 0)
  editorWrapColumns = 0
  parseJson(renderPlanJson(r, pane))

proc drawnLines(plan: JsonNode): seq[int] =
  ## The 1-based lines the plan has rows for, top to bottom, each once (a
  ## wrapped line's rows share its number).
  for n in plan.nodesWith(EditorRowAttribute):
    let line = parseInt(n.attr(EditorRowAttribute))
    if result.len == 0 or result[^1] != line:
      result.add line

proc rowsOfLine(plan: JsonNode; line: int): seq[JsonNode] =
  for n in plan.nodesWith(EditorRowAttribute):
    if n.attr(EditorRowAttribute) == $line: result.add n

proc chevronOf(row: JsonNode): JsonNode =
  ## The row's fold chevron (`data-ct-fold`), or nil when it draws none.
  let found = row.nodesWith("data-ct-fold")
  if found.len > 0: found[0] else: nil

proc chevronState(row: JsonNode): string =
  let c = row.chevronOf
  if c.isNil: "<none>" else: c.attr("data-ct-fold")

suite "a folded block in the GPUI editor":
  test "a folded block has no rows; its head is collapsed, with the ellipsis":
    let plan = draw(foldedAt(FoldSource, [1]))
    # The desktop draws lines 1, 6 and 7 (`hiddenRanges` hides 2-5).
    ck plan.drawnLines == @[1, 6, 7]
    let head = plan.rowsOfLine(1)
    ck head.len == 1
    # THE COLLAPSED CHEVRON, from its own icon file.
    ck head[0].chevronState == "collapsed"
    ck head[0].chevronOf.attr("src") == foldCollapsedChevronPath()
    # THE ELLIPSIS after the head's text, on the head's row and nowhere else.
    let marks = plan.nodesWith(EditorFoldMarkerAttribute)
    ck marks.len == 1
    ck marks[0].attr(EditorFoldMarkerAttribute) == "1"
    ck marks[0].textOf == FoldMarkerText
    ck head[0].nodesWith(EditorFoldMarkerAttribute).len == 1
    # The line after the block is an ordinary row: no chevron, no ellipsis.
    ck plan.rowsOfLine(6)[0].chevronState == "<none>"

  test "unfolded: every line is drawn and every chevron is expanded":
    let plan = draw(foldedAt(FoldSource, []))
    ck plan.drawnLines == @[1, 2, 3, 4, 5, 6, 7]
    ck plan.rowsOfLine(1)[0].chevronState == "expanded"
    ck plan.rowsOfLine(1)[0].chevronOf.attr("src") == foldChevronPath()
    ck plan.rowsOfLine(3)[0].chevronState == "expanded"
    ck plan.nodesWith(EditorFoldMarkerAttribute).len == 0
    var collapsed = 0
    for c in plan.nodesWith("data-ct-fold"):
      if c.attr("data-ct-fold") == "collapsed": inc collapsed
    ck collapsed == 0

  test "an inner fold alone: its head is collapsed, the outer one is not":
    let plan = draw(foldedAt(FoldSource, [3]))
    ck plan.drawnLines == @[1, 2, 3, 5, 6, 7]
    ck plan.rowsOfLine(1)[0].chevronState == "expanded"
    ck plan.rowsOfLine(3)[0].chevronState == "collapsed"
    let marks = plan.nodesWith(EditorFoldMarkerAttribute)
    ck marks.len == 1
    ck marks[0].attr(EditorFoldMarkerAttribute) == "3"

  test "a fold inside a fold: only the outer head is drawn, and marked":
    let plan = draw(foldedAt(FoldSource, [3, 1]))
    ck plan.drawnLines == @[1, 6, 7]
    ck plan.rowsOfLine(3).len == 0
    ck plan.rowsOfLine(1)[0].chevronState == "collapsed"
    let marks = plan.nodesWith(EditorFoldMarkerAttribute)
    ck marks.len == 1
    ck marks[0].attr(EditorFoldMarkerAttribute) == "1"

  test "a wrapped folded head carries the ellipsis on its last row only":
    let plan = draw(foldedAt(LongHeadSource, [1]), cols = 20)
    ck plan.drawnLines == @[1, 3, 4]
    let head = plan.rowsOfLine(1)
    checkpoint("the head's rows: " & $head.len)
    ck head.len > 1
    # The chevron is the first row's; a continuation row draws none.
    ck head[0].chevronState == "collapsed"
    ck head[^1].chevronState == "<none>"
    ck head[^1].nodesWith(EditorFoldMarkerAttribute).len == 1
    var earlier = 0
    for row in head[0 .. ^2]:
      earlier += row.nodesWith(EditorFoldMarkerAttribute).len
    ck earlier == 0

whenEveryTestRan "the declared count was reached":
  check CHECKS == ExpectedAssertions
