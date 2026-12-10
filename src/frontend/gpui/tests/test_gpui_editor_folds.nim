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
import gpui/app/edit_arm
import view_vocabulary/pane_views
import view_vocabulary/editor_surface

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 50
  FoldSource = "def outer():\n    a = 1\n    if a:\n        b = 2\n" &
               "    return a\nprint(outer())\n"
    ## An indented block with a nested one, seven buffer lines (the trailing
    ## newline ends in an empty one): `def outer():` (line 1) opens lines
    ## 2-5, `    if a:` (line 3) opens line 4.
  LongHeadSource = "def outer(alpha, bravo, charlie, delta, echo):\n" &
                   "    return alpha\nprint(outer(1, 2, 3, 4, 5))\n"
    ## A head long enough to wrap at 20 columns, over a one-line block.
  # Line 1 opens lines 2-20; lines 21-30 are at the top level.
  LongBlockSource = block:
    var t = "def outer():\n"
    for i in 2 .. 20: t.add "    x" & $i & " = " & $i & "\n"
    for i in 21 .. 30: t.add "y" & $i & " = " & $i & "\n"
    t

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

proc drawSurface(surface: EditorSurface; cols = 0): JsonNode =
  ## The render plan of `surface`, wrapped at `cols` (0: unwrapped).
  gpui_reset_tree()
  editorWrapColumns = cols
  var r: GpuiRenderer
  let pane = r.createElement("div")
  discard renderEditor(r, pane, sourcePaneView(GpuiMedium).root, surface,
                       900, 0)
  editorWrapColumns = 0
  parseJson(renderPlanJson(r, pane))

proc draw(d: EditingDocument; cols = 0): JsonNode =
  ## The render plan of `d`'s whole surface, wrapped at `cols` (0: unwrapped).
  drawSurface(editorSurfaceForDocument(d, GpuiMedium, mutableHere = true),
              cols)

proc recordingSurface(text: string): EditorSurface =
  ## Debug mode's rows as GPUI builds them from the recording: one held row
  ## per recorded line and no editing document behind them (`main.nim`'s
  ## viewed-file window; the stop's window is `editorSurfaceFor`'s, row for
  ## row the same).
  result.medium = GpuiMedium
  result.path = "fold.py"
  result.viewportTop = 1
  let lines = text.split('\n')
  result.totalLineCount = lines.len
  for i, l in lines:
    result.rows.add EditorRow(line: i + 1, text: l, held: true)

proc readOnlyDocument(text: string): EditingDocument =
  ## The read-only document Debug mode's keys act on, over the same text.
  result = initEditingDocument("fold.py", text)
  result.setReadOnly(true)

proc lines(s: EditorSurface): seq[int] =
  ## The lines `s` draws rows for, top to bottom.
  for r in s.rows:
    if result.len == 0 or result[^1] != r.line:
      result.add r.line

proc rowKeys(s: EditorSurface): seq[(int, string)] =
  ## Each drawn row's line and text: what two surfaces must agree on to draw
  ## the same rows.
  for r in s.rows: result.add (r.line, r.text)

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

suite "Debug mode: the read-only rows redrawn over the rows drawn last":
  # GPUI's Debug mode redraws the caret and the folds over the surface it
  # drew last (`main.drawDebugDocument`), not over a rebuilt window. Each
  # redraw below is made that way and compared with the same folds applied to
  # the recording's rows afresh, which is what a scroll or a step draws.
  test "an unfold, and a caret moved into a fold, draw the block again":
    let recorded = recordingSurface(FoldSource)
    var d = readOnlyDocument(FoldSource)
    discard d.applyNamed("fold", OpArgs(), 1_000)
    let folded = withFolds(recorded, foldsOf(d))
    ck folded.lines == @[1, 6, 7]
    # UNFOLD: the block's lines come back without a rebuild.
    discard d.applyNamed("unfold", OpArgs(), 2_000)
    let unfolded = withFolds(folded, foldsOf(d))
    checkpoint("after the unfold: " & $unfolded.lines)
    ck unfolded.lines == @[1, 2, 3, 4, 5, 6, 7]
    ck unfolded.rowKeys == withFolds(recorded, foldsOf(d)).rowKeys
    # FOLD AGAIN, THEN DOWN: the caret enters the block, which is drawn open
    # (a fold that holds the caret is drawn open, `foldsOf`).
    discard d.applyNamed("fold", OpArgs(), 3_000)
    let refolded = withFolds(unfolded, foldsOf(d))
    ck refolded.lines == @[1, 6, 7]
    discard d.applyNamed("move-line-down", OpArgs(), 4_000)
    ck d.caretLine == 2
    let entered = withFolds(refolded, foldsOf(d))
    checkpoint("after Down into the fold: " & $entered.lines)
    ck entered.lines == @[1, 2, 3, 4, 5, 6, 7]
    ck entered.rowKeys == withFolds(recorded, foldsOf(d)).rowKeys
    # And GPUI draws a row for each of them.
    ck drawSurface(entered).drawnLines == @[1, 2, 3, 4, 5, 6, 7]

  test "withReadOnlyDocument: the caret, and the folds a rebuilt window gets":
    var d = readOnlyDocument(FoldSource)
    discard d.applyNamed("fold", OpArgs(), 1_000)
    let drawn = withReadOnlyDocument(recordingSurface(FoldSource), d)
    ck drawn.lines == @[1, 6, 7]
    ck drawn.caretLine == 1
    ck drawn.caretColumn == 1
    discard d.applyNamed("move-line-down", OpArgs(), 2_000)
    let again = withReadOnlyDocument(drawn, d)
    ck again.caretLine == 2
    ck again.rowKeys ==
      withReadOnlyDocument(recordingSurface(FoldSource), d).rowKeys
    # BACK OUT, the fold is drawn closed again: it never left the model.
    # The desktop's rows part here — `revealOffset` took the fold out of
    # `EditorState.folded` on the way in, so its block stays open (lines
    # 1-7). This pins the native rule; see `foldsOf` for the difference.
    discard d.applyNamed("move-line-up", OpArgs(), 3_000)
    let back = withReadOnlyDocument(again, d)
    ck back.lines == @[1, 6, 7]
    ck back.rowKeys ==
      withReadOnlyDocument(recordingSurface(FoldSource), d).rowKeys

suite "Edit mode: the caret follow counts the rows a fold leaves":
  test "a caret on a drawn row below a fold does not scroll the rows":
    # The edit arm's window is five DRAWN lines: with lines 2-20 folded it
    # shows 1 and 21-24, and a caret moved to 24 (its fifth row) keeps them.
    let arm = newGpuiEditArm("", "fold.py", LongBlockSource)
    discard arm.doc.applyNamed("fold", OpArgs(), 1_000)
    ck arm.surfaceOf(5).lines == @[1, 21, 22, 23, 24]
    arm.doc.moveCaretTo(23, 0)
    let still = arm.surfaceOf(5)
    checkpoint("rows with the caret on line 24: " & $still.lines)
    ck arm.viewportTop == 1
    ck still.lines == @[1, 21, 22, 23, 24]
    # One drawn line further, the rows move by one drawn row.
    arm.doc.moveCaretTo(24, 0)
    ck arm.surfaceOf(5).lines == @[21, 22, 23, 24, 25]

whenEveryTestRan "the declared count was reached":
  check CHECKS == ExpectedAssertions
