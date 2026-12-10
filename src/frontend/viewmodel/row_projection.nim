## row_projection.nim — PLAT-28: `EditorRow` as a **projection** of the
## decoration model rather than a parallel structure.
##
## Owns: PLAT-28's fifth deliverable. *"`EditorRow` (the existing 435-line
## cross-front-end read model) re-expressed as a projection of this, not a
## parallel structure. Its `EditorMark`, `EditorPointer`, `EditorProvenance`,
## `EditorFlowState` and `EditorValue` are KEPT; what changes is where they
## come from."*
##
## So none of those five types is redefined here. `editor_rows.nim` stays the
## vocabulary — it is imported, not restated — and this module is the one place
## that says which decoration produces which field.
##
## =========================================================================
## A VIEWMODEL MODULE, OVER ROWS THE CORE MAKES WITHOUT KNOWING THIS
## =========================================================================
##
## The rows themselves — which lines a viewport shows, their text with the
## tabs expanded, which of them are held, and the decorations that start on
## each — are the editor core's `editor/line_rows.nim`, and the core carries
## those decorations as data: a line class is a string to it, an inline
## widget's text a string. This module, beside `editing_core.nim`, is where
## CodeTracer gives the strings their meaning. The class names below are
## CodeTracer's, the `EditorRow` they decode into is CodeTracer's cross-medium
## vocabulary (`common/view_vocabulary/editor_rows`), and `decorationsForRow`
## is how CodeTracer's marks, pointer, flow states and inline values enter
## the core: as decorations this module makes.
##
## Until 2026-12-10 the whole projection was a module of `viewmodel/editor/`,
## so the reusable core imported CodeTracer's row vocabulary — the import
## `ci/test/front-end-layering.sh` refuses for a core (`core-imports-outside`).
## `line_rows` is re-exported, so a caller of the projection imports this one
## module.
##
## =========================================================================
## THE CLASS NAMES ARE A CODEC, IN BOTH DIRECTIONS, AND IT REFUSES
## =========================================================================
##
## A `dkLine` decoration carries a `lineClass` string, because `decoration.nim`
## is the GENERIC model and must not know what a breakpoint is. The mapping
## between those strings and `EditorMark` / `EditorPointer` / `EditorFlowState`
## therefore lives here, as total `case` expressions in both directions with no
## `else` on the enum side — so a new `EditorMark` member does not compile
## until it has been given a class name.
##
## The string side cannot be made total by the compiler, so it REFUSES: an
## unknown class raises rather than answering `emNone`. §36a — *"a guard that
## repairs a value silently must be a guard that RAISES"* — and the repair here
## would be the worst kind, because `emNone` is what a line with no breakpoint
## looks like, so a typo in a class name would present as a gutter that simply
## never shows anything.

import std/strutils

import ./editor/line_rows

import ../../common/view_vocabulary/editor_rows

export line_rows, editor_rows

type
  RowProjectionError* = object of ValueError

const
  MarkClassNone* = "ct-mark-none"
  MarkClassBreakpoint* = "ct-mark-breakpoint"
  MarkClassBreakpointDisabled* = "ct-mark-breakpoint-disabled"
  MarkClassTracepoint* = "ct-mark-tracepoint"
  MarkClassBreakpointTracepoint* = "ct-mark-breakpoint-tracepoint"

  PointerClassNone* = "ct-pointer-none"
  PointerClassInspection* = "ct-pointer-inspection"
  PointerClassExecution* = "ct-pointer-execution"

  FlowClassUnknown* = "ct-flow-unknown"
  FlowClassTaken* = "ct-flow-taken"
  FlowClassNotTaken* = "ct-flow-not-taken"

  InlineValueSeparator* = " = "
    ## The one separator, spelled once. `inlineTextOf` REFUSES a name
    ## containing it, which is what makes the first-occurrence split in
    ## `editorValueOf` exact rather than usually right.

func classOfMark*(m: EditorMark): string =
  case m
  of emNone: MarkClassNone
  of emBreakpoint: MarkClassBreakpoint
  of emBreakpointDisabled: MarkClassBreakpointDisabled
  of emTracepoint: MarkClassTracepoint
  of emBreakpointTracepoint: MarkClassBreakpointTracepoint

func markOfClass*(cls: string): EditorMark =
  if cls == MarkClassNone: emNone
  elif cls == MarkClassBreakpoint: emBreakpoint
  elif cls == MarkClassBreakpointDisabled: emBreakpointDisabled
  elif cls == MarkClassTracepoint: emTracepoint
  elif cls == MarkClassBreakpointTracepoint: emBreakpointTracepoint
  else:
    raise newException(RowProjectionError,
      "markOfClass: '" & cls & "' is not a declared mark class. Refused " &
      "rather than answered `emNone`: a line with no breakpoint is what " &
      "`emNone` means, so a typo would present as a gutter that never shows " &
      "anything.")

func classOfPointer*(p: EditorPointer): string =
  case p
  of eptNone: PointerClassNone
  of eptInspection: PointerClassInspection
  of eptExecution: PointerClassExecution

func pointerOfClass*(cls: string): EditorPointer =
  if cls == PointerClassNone: eptNone
  elif cls == PointerClassInspection: eptInspection
  elif cls == PointerClassExecution: eptExecution
  else:
    raise newException(RowProjectionError,
      "pointerOfClass: '" & cls & "' is not a declared pointer class.")

func classOfFlow*(f: EditorFlowState): string =
  case f
  of efsUnknown: FlowClassUnknown
  of efsTaken: FlowClassTaken
  of efsNotTaken: FlowClassNotTaken

func flowOfClass*(cls: string): EditorFlowState =
  if cls == FlowClassUnknown: efsUnknown
  elif cls == FlowClassTaken: efsTaken
  elif cls == FlowClassNotTaken: efsNotTaken
  else:
    raise newException(RowProjectionError,
      "flowOfClass: '" & cls & "' is not a declared flow class.")

# THE PREDICATES ARE DERIVED FROM THE ENUMS THROUGH THE ENCODERS, not kept as
# lists beside them. A hand-kept list missed `emBreakpointTracepoint` when it
# was added, and `editorRowsOf` then raised on every line carrying both kinds
# of point. The `case` in each `classOf*` is exhaustive, so a new enum value
# cannot compile without a class, and through these loops it is accepted here
# too.

func isMarkClass*(cls: string): bool =
  for m in EditorMark:
    if cls == classOfMark(m): return true
  false

func isPointerClass*(cls: string): bool =
  for p in EditorPointer:
    if cls == classOfPointer(p): return true
  false

func isFlowClass*(cls: string): bool =
  for f in EditorFlowState:
    if cls == classOfFlow(f): return true
  false

func inlineTextOf*(v: EditorValue): string =
  ## An `EditorValue` as the text an inline widget shows.
  if v.name.contains(InlineValueSeparator):
    raise newException(RowProjectionError,
      "inlineTextOf: the name '" & v.name & "' contains the separator '" &
      InlineValueSeparator & "'. Refused rather than escaped: the decode is a " &
      "split at the FIRST separator, and a name containing one would make the " &
      "round trip silently wrong for exactly the values whose names are odd.")
  v.name & InlineValueSeparator & v.value

func editorValueOf*(text: string): EditorValue =
  let i = text.find(InlineValueSeparator)
  if i < 0:
    raise newException(RowProjectionError,
      "editorValueOf: '" & text & "' carries no '" & InlineValueSeparator &
      "'. An inline widget that is not an inline VALUE has no name to report, " &
      "and inventing one would put a row's `values` beside a widget that is " &
      "an inlay or a type hint.")
  EditorValue(name: text[0 ..< i],
              value: text[i + InlineValueSeparator.len .. ^1])

func valueWidth*(v: EditorValue): int =
  ## The cells an inline value occupies, as a BYTE count of its rendered text.
  ##
  ## **A byte count and not a display width, deliberately, and this is a
  ## limitation rather than a shortcut.** A display width is what
  ## `wrap.cellsOf` measures, and this codec measures nothing: every caller
  ## that needs cells for a *projection* computes them with `wrap.cellsOf`;
  ## `PLAT28-DG2`'s neighbours in `decoration.FiledDecorationGaps` are where
  ## this is recorded.
  inlineTextOf(v).len

func decorationsForRow*(mark: EditorMark; pointer: EditorPointer;
                        flow: EditorFlowState;
                        values: openArray[EditorValue];
                        lineStart, lineLen, baseId: int): seq[Decoration] =
  ## **THE OTHER DIRECTION**: the decorations a row's four vocabulary values
  ## are. Exported because a producer builds them and because the round trip
  ## `decorationsForRow -> editorRowsOf` is what `LAW-D*`'s projection cases
  ## assert — a codec tested in one direction is a codec half tested.
  result = @[]
  var id = baseId
  if mark != emNone:
    result.add decoration(id, lineStart, lineStart,
                          linePayload(classOfMark(mark)))
    inc id
  if pointer != eptNone:
    result.add decoration(id, lineStart, lineStart,
                          linePayload(classOfPointer(pointer)))
    inc id
  if flow != efsUnknown:
    result.add decoration(id, lineStart, lineStart,
                          linePayload(classOfFlow(flow)))
    inc id
  for v in values:
    let text = inlineTextOf(v)
    result.add decoration(id, lineStart + lineLen, lineStart + lineLen,
                          inlineWidget(text.len, text))
    inc id

proc editorRowsOf*(p: RowProjection): seq[EditorRow] =
  ## **THE PROJECTION.** The core's rows (`line_rows.lineRowsOf`), each
  ## decoded into the four vocabulary fields.
  ##
  ## The line decorations are read in the set's payload order, so a later
  ## class of one kind overrides an earlier one. The order of `values` is the
  ## decoration set's own order at each position, which is `LAW-D5`'s total
  ## order applied (`sortedAtPosition`): two inline values on one line appear
  ## in a declared order rather than in whichever order a producer happened to
  ## add them.
  result = @[]
  for r in lineRowsOf(p):
    var row = EditorRow(line: r.line, held: r.held, text: r.text,
                        pointer: eptNone, mark: emNone, flow: efsUnknown,
                        values: @[])
    for d in r.lineDecorations:
      let cls = d.payload.lineClass
      if isMarkClass(cls): row.mark = markOfClass(cls)
      elif isPointerClass(cls): row.pointer = pointerOfClass(cls)
      elif isFlowClass(cls): row.flow = flowOfClass(cls)
      else:
        raise newException(RowProjectionError,
          "editorRowsOf: line decoration class '" & cls & "' belongs to no " &
          "declared vocabulary. A row has four fields and this is none of " &
          "them; ignoring it would be a decoration nothing draws and " &
          "nothing reports.")
    for e in r.inlineWidgets:
      row.values.add editorValueOf(e.payload.inlineText)
    result.add row
