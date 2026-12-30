## views/isonim_step_list_view.nim
##
## IsoNim DOM-rendering view for the Step List panel.
##
## Renders a live, reactive DOM tree driven by ``StepListVM`` signals.
## Replaces the legacy Karax ``method render`` in
## ``frontend/ui/step_list.nim`` (the IsoNim view is the single source
## of truth for the panel's DOM).
##
## Both renderer overloads (Mock and Web) produce the same outer
## structure mirroring the legacy view's class hooks so any CSS
## styling and DOM-based tests keep working::
##
##   div.step-list
##     div.step-list-lines-box
##       div.step-lines
##         div.step-line[.active-step-line]               Line rows
##           span.step-line-column.step-line-delta        text "<delta>"
##           span.step-line-column.step-line-location   (display: contents)
##             span.step-line-file      text "<file>:<line>"
##             span.step-line-function  text "<fn>" (empty when none)
##           span.step-line-column.step-line-source-code
##             pre.step-line-pre[.active-step-line-pre|.inactive-step-line-pre]
##               code   text "<source>"
##           span.step-line-column.step-line-flow-values
##             span.step-line-flow-value (one per value)
##               span.step-line-flow-value-expression
##                 text "<expr>"
##               span.step-line-flow-value-repr
##                 text "<value>"
##         div.step-line.step-line-call                   Call rows
##           span.step-line-description.step-line-call-description
##             text "<source>"
##           span.step-line-args
##             span.step-line-value
##               span.step-line-value-expression
##                 text "<expr>"
##               span.step-line-value-repr
##                 text "<value>"
##         div.step-line.step-line-return                 Return rows
##           span.step-line-description.step-line-return-description
##             text "<source>"
##           span.step-line-return-value (only when values.len > 0)
##             span.step-line-return-value-expression
##               text "<values[0].expression>"
##             span.step-line-return-value-repr
##               text "<values[0].value>"
##
## Reactive surface: a single outer ``createRenderEffect`` rebuilds the
## ``.step-lines`` body whenever ``vm.lineSteps`` or
## ``vm.currentLocation`` changes.  ``isCurrentRow`` (in
## ``viewmodels/step_list_vm.nim``) drives the ``active-step-line``
## modifier on Line rows — same triple-equality the legacy view used
## (``rrTicks`` + ``path`` + ``line``).  Click handlers on Line rows
## dispatch ``StepListVM.jumpToStepLine`` so the live debugger
## advances to the corresponding step.

import std/os
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  # The DSL's calls on a `WebRenderer` resolve where the generic view is
  # instantiated; the overloads must be in scope there.
  import isonim/web/web_renderer

import ../store/types
import ../viewmodels/step_list_vm

# The generic view expands the DSL where it is instantiated.
export signals, computation, components

# ---------------------------------------------------------------------------
# Reactive helpers used inside DSL expressions
# ---------------------------------------------------------------------------

proc deltaText(line: StepLine): string =
  ## Steps from the current position: "+2" ahead, "-3" behind, "0" here.
  if line.delta > 0: "+" & $line.delta else: $line.delta

proc fileLineText(loc: StepLineLocation): string =
  loc.path.extractFilename() & ":" & $loc.line

proc preClasses(isCurrent: bool): string =
  if isCurrent: "active-step-line-pre step-line-pre"
  else: "inactive-step-line-pre step-line-pre"

proc rowClass(isCurrent: bool): string =
  if isCurrent: "step-line active-step-line"
  else: "step-line"

proc onLineClick(vm: StepListVM; line: StepLine): proc() =
  let captured = line
  result = proc() = vm.jumpToStepLine(captured)

proc renderDeltaAndLocation[R, N](r: R; row: N; line: StepLine) =
  ## Every row starts with the same two columns, so a call or a return lines
  ## up with the code lines around it: the step count, then where it is —
  ## the file and line in the code font, the function after it, quieter.
  mixin appendChild, setAttribute
  let delta = ui(r):
    span(class = "step-line-column step-line-delta"):
      text deltaText(line)
  r.appendChild(row, delta)
  let loc = ui(r):
    span(class = "step-line-column step-line-location"):
      span(class = "step-line-file"):
        text fileLineText(line.location)
      # Always there, empty when the step has no function: the file and the
      # function are two columns of the list's grid (step_list.styl), so a
      # row without one must still fill the slot or its code would move left.
      span(class = "step-line-function"):
        text line.location.functionName
  r.setAttribute(loc, "title",
    line.location.path & ":" & $line.location.line &
      (if line.location.functionName.len > 0: " · " & line.location.functionName else: ""))
  r.appendChild(row, loc)

proc renderLineRow[R, N](r: R; vm: StepListVM; line: StepLine;
                         isCurrent: bool): N =
  mixin appendChild
  var body: N
  result = ui(r):
    tdiv(role = "button", tabindex = "0", class = rowClass(isCurrent),
         onclick = onLineClick(vm, line)):
      discard
  renderDeltaAndLocation[R, N](r, result, line)
  body = ui(r):
    span(class = "step-line-column step-line-source-code"):
      pre(class = preClasses(isCurrent)):
        code:
          text line.sourceLine
  r.appendChild(result, body)
  let values = ui(r):
    span(class = "step-line-column step-line-flow-values"):
      for valueIndex in 0 ..< line.values.len:
        let fv = line.values[valueIndex]
        span(class = "step-line-flow-value"):
          span(class = "step-line-flow-value-expression"):
            text fv.expression
          span(class = "step-line-flow-value-repr"):
            text fv.value
  r.appendChild(result, values)

proc renderCallRow[R, N](r: R; line: StepLine): N =
  ## A call: the "call" badge and the function, then its arguments.
  mixin appendChild
  result = ui(r):
    tdiv(class = "step-line step-line-call"):
      discard
  renderDeltaAndLocation[R, N](r, result, line)
  let body = ui(r):
    span(class = "step-line-column step-line-description step-line-call-description"):
      span(class = "step-line-kind"):
        text "call"
      span(class = "step-line-kind-name"):
        text line.sourceLine
  r.appendChild(result, body)
  let args = ui(r):
    span(class = "step-line-column step-line-args"):
      for valueIndex in 0 ..< line.values.len:
        let arg = line.values[valueIndex]
        span(class = "step-line-value"):
          span(class = "step-line-value-expression"):
            text arg.expression
          span(class = "step-line-value-repr"):
            text arg.value
  r.appendChild(result, args)

proc renderReturnRow[R, N](r: R; line: StepLine): N =
  ## A return: the "return" badge and the function, then the value it gave.
  mixin appendChild
  result = ui(r):
    tdiv(class = "step-line step-line-return"):
      discard
  renderDeltaAndLocation[R, N](r, result, line)
  let body = ui(r):
    span(class = "step-line-column step-line-description step-line-return-description"):
      span(class = "step-line-kind"):
        text "return"
      span(class = "step-line-kind-name"):
        text line.sourceLine
  r.appendChild(result, body)
  let valueCol = ui(r):
    span(class = "step-line-column step-line-args"):
      discard
  if line.values.len > 0:
    let arg = line.values[0]
    let v = ui(r):
      span(class = "step-line-return-value"):
        span(class = "step-line-return-value-expression"):
          text arg.expression
        span(class = "step-line-return-value-repr"):
          text arg.value
    r.appendChild(valueCol, v)
  r.appendChild(result, valueCol)

proc renderStepListShell[R, N](r: R; linesContainer, emptyNode: var N): N =
  ui(r):
    tdiv(class = "step-list"):
      tdiv(class = "step-list-lines-box"):
        tdiv(ref = linesContainer, class = "step-lines"):
          discard
      # D-78: the shared empty message while there is no step to show.
      tdiv(ref = emptyNode, class = "step-list-empty"):
        text "No steps around this point yet."

# ---------------------------------------------------------------------------
# The panel
# ---------------------------------------------------------------------------

proc renderStepListPanel*[R, N](r: R; vm: StepListVM): N =
  ## The Step List panel, under any renderer (Shared-DOM-Front-Ends D3),
  ## mounted on the desktop by `ui/panel_host`. The rows are rebuilt from
  ## `vm.lineSteps` whenever it or the current location changes.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin clearChildren, appendChild, setAttribute
  var linesContainer, emptyNode: N
  let panel = renderStepListShell[R, N](r, linesContainer, emptyNode)

  createRenderEffect proc() =
    let lines = vm.lineSteps.val
    let loc = vm.currentLocation.val
    r.clearChildren(linesContainer)
    r.setAttribute(emptyNode, "class",
      if lines.len == 0: "step-list-empty" else: "step-list-empty hidden")
    for lineIndex in 0 ..< lines.len:
      let line = lines[lineIndex]
      let row = case line.kind
        of slkLine:
          renderLineRow[R, N](r, vm, line, isCurrentRow(line, loc))
        of slkCall:
          renderCallRow[R, N](r, line)
        of slkReturn:
          renderReturnRow[R, N](r, line)
      r.appendChild(linesContainer, row)

  panel
