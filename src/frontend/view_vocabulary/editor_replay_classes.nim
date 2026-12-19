## view_vocabulary/editor_replay_classes.nim — the class names the desktop's
## editor gives a replay's facts, for every front end that draws its DOM.
##
## The desktop's editor marks what the replay knows about a line with
## Monaco decorations whose class names its stylesheets draw: the execution
## line (`ui/editor.colorLines`), the glyph-margin mark of a breakpoint or a
## tracepoint (`ui/trace`), and the anchor a flow value is drawn after
## (`ui/flow`). A front end that draws the shared editor DOM
## (`editor_frame_view`) draws those facts only if it gives them the same
## names, so the names are chosen here, once, and the desktop calls the same
## procs. The strings are read by the screen oracle and the scenario
## captures, so they are kept byte for byte as the desktop has written them.

import std/strutils

import ../../common/view_vocabulary/editor_rows
from ../ui/flow_line_styles import FlowLineHitClass, FlowLineSkipClass
import ./editor_dom_frame

func executionLineClass*(line: int): string =
  ## The whole-line class of the line the replay is stopped on, `line` as the
  ## editor numbers it (1-based, within an expansion when the editor shows
  ## one).
  "on on-" & $line

const ExecutionLineCallClass* = "on"
  ## The call view's execution line: one function's body, so the line's
  ## number is not part of its name.

func glyphMarginClassOf*(mark: EditorMark; traced: bool): string =
  ## The glyph-margin class of a line carrying `mark`; `traced`: the editor
  ## holds a tracepoint on the line that the points store has not swept yet.
  ## Empty: no glyph.
  case mark
  of emBreakpoint:
    if traced: "gutter-glyph-breakpoint-tracepoint" else: "gutter-glyph-breakpoint"
  of emBreakpointTracepoint: "gutter-glyph-breakpoint-tracepoint"
  of emBreakpointDisabled: "gutter-glyph-breakpoint-disabled"
  of emTracepoint: "gutter-glyph-tracepoint"
  of emNone:
    if traced: "gutter-glyph-tracepoint" else: ""

func conditionalGlyphClass*(glyphClass, condition: string): string =
  ## A breakpoint's glyph class with its condition said: a condition on a
  ## line that only traces does not change its glyph.
  if condition.len > 0 and glyphClass.len > 0 and glyphClass != "gutter-glyph-tracepoint":
    glyphClass & " gutter-glyph-conditional"
  else:
    glyphClass

func conditionHover*(condition: string): string =
  "Breakpoint condition: " & condition

func flowInlineAnchorClass*(expression: string): string =
  ## The class of the zero-width decoration a flow value of `expression` is
  ## drawn after (`afterContentClassName`).
  "flow-inline-decoration " & expression

func isWholeLineStyle*(className: string; classSet: bool): bool =
  ## Whether the desktop's line style with class `className` decorates the
  ## whole line (`ui/editor.lineStyleDecorations`): no class, the execution
  ## line, or a diff line. Any other class decorates the line's text from its
  ## first non-blank column to its end.
  ##
  ## The branch marks (`flow-taken` / `flow-not-taken`) are NOT whole-line
  ## (UI-Design-Decisions.md D-56): the green or red sits behind the condition's
  ## own text and stops where the text stops, so the colour points at the test
  ## that was evaluated instead of banding the editor from edge to edge.
  not classSet or className.startsWith("on") or className == "diff-added" or
    className.startsWith("line-diff-")

const BranchMarkClasses* = ["flow-taken", "flow-not-taken"]
  ## The two branch marks. An editor hands these to `decorationsByLine` as its
  ## `textWide` classes, so the mark is drawn over the condition's text only
  ## (D-56); `isWholeLineStyle` above is what keeps their range the text's.

func flowRowInlineClass*(flow: EditorFlowState): string =
  ## The inline class the desktop's flow layer gives a line the loaded flow
  ## says something about (`ui/flow_line_styles`); empty when it says nothing.
  case flow
  of efsTaken: FlowLineHitClass
  of efsNotTaken: FlowLineSkipClass
  of efsUnknown: ""

# ---------------------------------------------------------------------------
# A row's facts as the desktop's decorations
# ---------------------------------------------------------------------------

func firstNonBlank(lineText: string): int =
  ## Monaco's `getLineFirstNonWhitespaceColumn`, as a byte column (0 for a
  ## blank line, whose range Monaco clamps to the line's start).
  for i, c in lineText:
    if c notin {' ', '\t'}: return i
  0

proc lineStyleRequest*(ix: LineIndex; text: string; line1: int;
                       className, inlineClassName: string;
                       classSet: bool): DecoRequest =
  ## One of the desktop's line styles as a decoration
  ## (`ui/editor.lineStyleDecorations`): the line's text from its first
  ## non-blank column to its end, whole-line by `isWholeLineStyle`.
  let line0 = line1 - 1
  let start = ix.lineStart(line0)
  let lt = ix.lineText(text, line0)
  DecoRequest(fromOffset: start + firstNonBlank(lt), toOffset: start + lt.len,
    options: DecoOptions(className: className, inlineClassName: inlineClassName,
      isWholeLine: isWholeLineStyle(className, classSet)))

proc glyphRequest*(ix: LineIndex; line1: int; glyphClass: string): DecoRequest =
  ## A glyph-margin mark on a line (`ui/trace`): an empty range at its start.
  let start = ix.lineStart(line1 - 1)
  DecoRequest(fromOffset: start, toOffset: start,
    options: DecoOptions(glyphMarginClassName: glyphClass, stickiness: 1))

proc replayRowRequests*(rows: openArray[EditorRow]; ix: LineIndex;
                        text: string): seq[DecoRequest] =
  ## The decorations the desktop's editor gives the facts the rows carry:
  ## the execution line's whole-line class, each line's glyph-margin mark
  ## and the loaded flow's line class. The inspection pointer and the
  ## inline values are not decorations on the desktop (the call stack's
  ## cursor and the flow layer's widgets), so they make none here.
  for row in rows:
    if row.line < 1 or row.line > ix.lineCount: continue
    if row.pointer == eptExecution:
      result.add lineStyleRequest(ix, text, row.line, executionLineClass(row.line), "",
                                  classSet = true)
    let glyph = glyphMarginClassOf(row.mark, traced = false)
    if glyph.len > 0:
      result.add glyphRequest(ix, row.line, glyph)
    let flow = flowRowInlineClass(row.flow)
    if flow.len > 0:
      result.add lineStyleRequest(ix, text, row.line, "", flow, classSet = false)
    if row.conditionSpans.len > 0:
      let line0 = row.line - 1
      let lineStart = ix.lineStart(line0)
      let lineLen = ix.lineText(text, line0).len
      for span in row.conditionSpans:
        if span.startCol >= 1 and span.endCol > span.startCol:
          let sOff = lineStart + min(lineLen, span.startCol - 1)
          let eOff = lineStart + min(lineLen, span.endCol - 1)
          if eOff > sOff:
            result.add DecoRequest(
              fromOffset: sOff,
              toOffset: eOff,
              options: DecoOptions(
                inlineClassName: conditionHighlightClass(span.kind),
                isWholeLine: false))
