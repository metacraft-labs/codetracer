## line_rows.nim — a document projected onto ONE ROW PER LINE over a viewport,
## with the decorations on each line carried as DATA.
##
## The generic half of PLAT-28's projection. It answers *"which lines does
## this viewport show, with what text, which of them does it hold, and which
## decorations sit on each"* and nothing else. A line decoration's class is a
## string this module carries and never reads; an inline widget's text is a
## string it carries and never parses.
##
## =========================================================================
## WHAT A CLASS MEANS IS NOT DECIDED HERE
## =========================================================================
##
## Which class is a breakpoint, which is the execution pointer, which inline
## text is a variable's value: that is CodeTracer's vocabulary, and the module
## that gives these rows that meaning is the ViewModel's
## `viewmodel/row_projection.nim`, beside `editing_core.nim`. It builds the
## decorations CodeTracer's marks and flow states arrive as
## (`decorationsForRow`) and decodes these rows into `EditorRow`s
## (`editorRowsOf`).
##
## That is the layering rule for a reusable core: its code names no CodeTracer
## concept and imports nothing of CodeTracer's (`ci/test/front-end-layering.sh`,
## `core-imports-outside`). The field comments below still cite the CodeTracer
## callers whose contracts these fields serve (`SourceVM`, `EditorSurface`,
## `EditorRow`); a citation in a comment is not a dependency, and the
## decoration laws' vocabulary scan reads code with its comments dropped.
## Until this module was split out, the whole projection sat in
## `viewmodel/editor/` and the core imported `common/view_vocabulary/editor_rows`
## to do it.
##
## =========================================================================
## WHAT IT IMPORTS
## =========================================================================
##
## `decoration` (and through it `range_set`, `anchor` and `change_set`),
## `selection.ColumnPolicy` and `wrap.expandTabs`: a row is drawn in the
## editing core's columns, so its text is its line with the tabs expanded at
## the document's tab stops. `wrap` imports `isonim_tui/text/width`, so that
## width module is in this module's closure, as it is in every core module
## that measures a cell.

import ./decoration
from ./selection import ColumnPolicy
from ./wrap import expandTabs

export decoration

type
  RowProjection* = object
    ## Everything a row needs that is not a decoration.
    doc*: string
    policy*: ColumnPolicy
      ## The columns the rows are DRAWN in: each row's `text` is its line with
      ## the tabs expanded at `policy` (`wrap.expandTabs`), so a front end
      ## that counts the text's cells counts the editing core's columns — the
      ## caret's, the selection cells', the wrap rows'. The zero value
      ## (`tabSize` 0) leaves the text as the document holds it.
    decorations*: DecorationSet
    viewportTop*: int
      ## 1-based, the same base `LineRow.line` is in and the same base
      ## `EditorSurface.viewportTop` is in.
    viewportHeight*: int
      ## `0` means "every line", which is `editorSurfaceForProject`'s own
      ## convention rather than a second one.
    trailing*: TrailingLinePolicy
    heldFrom*, heldTo*: int
      ## The 1-based, inclusive range of lines whose text this projection
      ## actually holds. `0, 0` means all of them. A line outside it is
      ## `held = false` with `text = ""`, which is `source_vm.srkRequest` — and
      ## `editor_rows.EditorRow.held`'s own doc comment is why it is a separate
      ## field rather than an empty string: *"an empty-string default is
      ## exactly how a source pane silently renders blank"*.
    firstLine*: int
      ## The line number of `doc`'s FIRST line; `0` means `1`. A debug surface
      ## projects a WINDOW of a file — `SourceVM.visibleReads` is a contiguous
      ## run starting at `visibleFirstLine` — and its rows must carry the
      ## file's line numbers, not the window's. `viewportTop` is in the same
      ## numbering.
    requested*: seq[int]
      ## Lines, in `firstLine`'s numbering, whose text is NOT held — a window
      ## line the provider has not answered yet (`srkRequest`). Unlike
      ## `heldFrom`/`heldTo` it need not be a range: a window can hold lines
      ## 10–20 and 25–30 with the gap still in flight.

  TrailingLinePolicy* = enum
    ## What a projection does with the empty final line a file that ends in a
    ## newline produces.
    ##
    ## **AN ENUM AND NOT A `bool`**, because it is a decision two editors can
    ## disagree about and `editorSurfaceForProject`'s own comment says why it
    ## must not be taken per medium: *"done HERE rather than at each medium so
    ## three editors cannot disagree about how long a file is"*. A flag called
    ## `dropTrailing` reads as an implementation detail; this reads as the
    ## decision it is.
    tlpKeep
      ## Every `'\n'`-delimited line, including a final empty one. This is
      ## `text_store`'s and `wrap`'s convention and it is what the coordinate
      ## model counts.
    tlpDropFinalEmpty
      ## Drop the empty final line of a file that ends in a newline, which is
      ## the number a user counts and what `editorSurfaceForProject` reports.

  LineRow* = object
    ## One line of the viewport: its number, its text, whether the text is
    ## held, and the decorations that start on it, uninterpreted.
    ##
    ## Marks (a styled span) and block widgets (content BETWEEN lines) are not
    ## a property of one row, so a row does not carry them; they stay in the
    ## `DecorationSet` for the consumer that draws spans and gaps.
    line*: int
      ## In `RowProjection.firstLine`'s numbering (1-based).
    held*: bool
      ## False for a line outside `heldFrom .. heldTo` or listed in
      ## `requested`. Its `text` is then `""`, and this flag is what tells it
      ## apart from an empty line.
    text*: string
      ## The line with its tabs expanded at `RowProjection.policy`.
    lineDecorations*: seq[Decoration]
      ## Every `dkLine` decoration that starts on this line — from its first
      ## byte through its line terminator — in the set's payload order, so a
      ## consumer that lets a later class override an earlier one reads them
      ## in the order they were declared.
    inlineWidgets*: seq[Decoration]
      ## Every `dkInlineWidget` that starts on this line. Positions come in the
      ## order the payload sequence first reaches them, and the widgets at one
      ## position in `LAW-D5`'s total order (`sortedAtPosition`), so two
      ## widgets on one line come back in a declared order rather than in
      ## whichever order a producer happened to add them.

func projectionLines*(doc: string): seq[string] =
  ## `'\n'`-delimited, the same convention `text_store` and `wrap` use.
  ##
  ## **A SECOND SPELLING OF `wrap.documentLines`**, kept from when this
  ## projection imported nothing of `wrap`. The two are asserted EQUAL over
  ## every corpus document by `test_editor_decoration_laws.nim`, which imports
  ## both — §30's remedy when a second copy exists is to grade the two copies
  ## against each other rather than to trust the comment.
  result = @[]
  var start = 0
  for i, ch in doc:
    if ch == '\n':
      result.add doc[start ..< i]
      start = i + 1
  result.add doc[start .. ^1]

func projectionLineStarts*(doc: string): seq[int] =
  let ls = projectionLines(doc)
  result = newSeq[int](ls.len)
  var off = 0
  for i in 0 ..< ls.len:
    result[i] = off
    off += ls[i].len + 1

proc projectionLinesFor*(doc: string; trailing: TrailingLinePolicy):
                        seq[string] =
  ## **THE ONE PLACE `TrailingLinePolicy` IS APPLIED** (PLAT-34 extracted it;
  ## §30b). `lineRowsOf` below calls it, and so does
  ## `view_vocabulary/editor_surface.editorSurfaceForDocument`, which used to
  ## carry its own `splitLines`-and-drop — a THIRD spelling of a decision this
  ## enum exists to make once. One function, two callers, and the mutation
  ## goes on the function, so an edit to the policy reddens both consumers at
  ## once rather than letting one of them go on agreeing with itself.
  result = projectionLines(doc)
  if trailing == tlpDropFinalEmpty and result.len > 1 and
     result[^1].len == 0 and doc.len > 0 and doc[^1] in {'\n', '\r'}:
    result.setLen(result.len - 1)

proc lineRowsOf*(p: RowProjection): seq[LineRow] =
  ## **THE PROJECTION.** One pass over the viewport's lines, collecting the
  ## decorations that start on each. Total: it reads no class and refuses
  ## nothing, because a class it cannot read is not its question — the
  ## consumer that gives the classes a meaning is the one that can refuse one.
  let ls = projectionLinesFor(p.doc, p.trailing)
  let starts = projectionLineStarts(p.doc)
  let base = max(1, p.firstLine)
  let lastLine = if p.viewportHeight <= 0: high(int)
                 else: p.viewportTop + p.viewportHeight - 1
  result = @[]
  for idx in 0 ..< ls.len:
    let line = base + idx
    if line < p.viewportTop: continue
    if line > lastLine: break
    let held = ((p.heldFrom == 0 and p.heldTo == 0) or
                (line >= p.heldFrom and line <= p.heldTo)) and
               line notin p.requested
    var row = LineRow(line: line, held: held,
                      text: if held: expandTabs(ls[idx], p.policy) else: "",
                      lineDecorations: @[], inlineWidgets: @[])
    let lo = starts[idx]
    let hi = starts[idx] + ls[idx].len
    for d in p.decorations.payloads:
      let pos = d.value.fromAnchor.pos
      if pos < lo or pos > hi: continue
      case d.payload.kind
      of dkLine: row.lineDecorations.add d
      of dkMark, dkBlockWidget: discard
      of dkInlineWidget: discard
    # THE INLINE WIDGETS COME SECOND AND THROUGH `sortedAtPosition`, so the
    # order is the declared one rather than the payload sequence's.
    var seenPositions: seq[int] = @[]
    for d in p.decorations.payloads:
      if d.payload.kind != dkInlineWidget: continue
      let pos = d.value.fromAnchor.pos
      if pos < lo or pos > hi: continue
      var seen = false
      for q in seenPositions:
        if q == pos: seen = true
      if seen: continue
      seenPositions.add pos
      for e in p.decorations.sortedAtPosition(pos):
        if e.payload.kind != dkInlineWidget: continue
        row.inlineWidgets.add e
    result.add row
