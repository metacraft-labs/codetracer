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
  ## line, a diff line, or a flow-taken mark. Any other class decorates the
  ## line's text from its first non-blank column.
  not classSet or className.startsWith("on") or className == "diff-added" or
    className.startsWith("line-diff-") or className == "flow-taken" or
    className == "flow-not-taken"

func flowRowInlineClass*(flow: EditorFlowState): string =
  ## The inline class the desktop's flow layer gives a line the loaded flow
  ## says something about (`ui/flow_line_styles`); empty when it says nothing.
  case flow
  of efsTaken: FlowLineHitClass
  of efsNotTaken: FlowLineSkipClass
  of efsUnknown: ""
