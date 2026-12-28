## The main code editor's Omniscience values, in the shape the shared
## three-mode overlay draws (`ui/review_omniscience_overlay.placeReviewOmniscience`).
##
## The editor's right-click menu offers Default, Inline and Timeline
## ("Omniscience · This Editor"). Default is the flow component's own drawing
## (`ui/flow.nim`); Inline and Timeline are the overlay the Unified Diff and the
## stories already use. The overlay reads a document and one annotation per
## line, so this module turns the flow window the editor has loaded into those:
## the same values Default shows for the current position and the passes the
## loop controls name, and — for a line inside a loop — one column per pass,
## starting at the selected one, which is what the Timeline's loop table draws.
##
## Pure, and on every backend, so the unit suite can hold it. It lives in
## `ui/`, not `viewmodel/`, because it builds the review adapter's value types
## (`ui/review_flow_adapter`); a ViewModel may not import a view
## (`ci/test/front-end-layering.sh`).

import std/strutils
import ../viewmodel/viewmodels/[diff_document, flow_layout, review_flow_overlay]
import ./review_flow_adapter

const
  EditorTimelineMaxColumns* = 60
    ## How many passes of a loop the Timeline's table is given, starting at the
    ## selected one. The table shows a few of them at a time; the loop control
    ## moves the start, exactly as it does in the Unified Diff. A cap keeps a
    ## thousand-pass loop from building a thousand cells per variable.

  EditorTimelinePassesBefore* = 3
    ## How many passes before the selected one the table starts at. Even at
    ## the narrowest cell the table has room for about seven columns, so the
    ## selected pass is always on screen and the reader sees what led to it.

func wholeFileDocument*(sourceLines: openArray[string]): DiffDocument =
  ## The editor's file as a document the overlay can read: every line a
  ## context line, numbered as in the file, so the overlay's model line and
  ## source line are the same number.
  result = DiffDocument(lines: newSeqOfCap[DiffDocumentLine](sourceLines.len))
  for i, text in sourceLines:
    result.lines.add(DiffDocumentLine(
      kind: dlkContext, text: text,
      oldNumber: i + 1, newNumber: i + 1,
      fileIndex: 0, hunkIndex: -1))

func chipOfLabel*(label: FlowLabel): ReviewValueChip =
  ## One value as the overlay's chip text: `before => after` when the line
  ## changed it, `=> after` when it only wrote it, `before` when it only read
  ## it — the form the overlay splits back into before and after.
  let text =
    case label.mode
    of fvmBeforeAndAfter: label.beforeText & " => " & label.afterText
    of fvmAfter: "=> " & label.afterText
    of fvmBefore: label.beforeText
  ReviewValueChip(name: label.expression, text: text, truncated: false)

func nameOnLine*(lineText, name: string): bool =
  ## Whether `name` is written on the line as a whole name — `order` is on
  ## `order.state = 1`, not on `orders.each`. A name in angle brackets
  ## (`<return_value>`) is the line's result, not a variable, and always counts.
  if name.len == 0:
    return false
  if name[0] == '<':
    return true
  const NameChars = {'a'..'z', 'A'..'Z', '0'..'9', '_'}
  var at = lineText.find(name)
  while at >= 0:
    let after = at + name.len
    if (at == 0 or lineText[at - 1] notin NameChars) and
       (after >= lineText.len or lineText[after] notin NameChars):
      return true
    at = lineText.find(name, at + 1)
  false

func keptLabels(labels: openArray[FlowLabel]; lineText: string): seq[FlowLabel] =
  ## The values Inline and Timeline draw on a line: one per name, the first —
  ## a line that ran twice in the shown pass (a lambda defined on it and called
  ## later) records its variables twice — and only names written on the line.
  ## Both modes tie a value to its name in the code; some recorders (Ruby) send
  ## every local on every line, and a `puts` line would otherwise grow a row
  ## for each of them in Timeline.
  for label in labels:
    if not nameOnLine(lineText, label.expression):
      continue
    var seen = false
    for kept in result:
      if kept.expression == label.expression:
        seen = true
        break
    if not seen:
      result.add(label)

func chipsOfStep(window: FlowLayoutWindow; stepIndex: int;
                 lineText: string): seq[ReviewValueChip] =
  for label in keptLabels(labelsForStep(window, stepIndex), lineText):
    result.add(chipOfLabel(label))

func editorOmniscienceAnnotations*(
    window: FlowLayoutWindow;
    locationTicks: int;
    selectedIterations: openArray[tuple[loopIndex: int, iteration: int]] = [];
    sourceLines: openArray[string] = [];
    maxColumns: int = EditorTimelineMaxColumns): seq[ReviewValueAnnotation] =
  ## One annotation per line that has values on screen, in line order.
  ##
  ## `selectedIterations` is the pass each loop control shows (a loop not named
  ## shows the pass the debugger is in), and `sourceLines` the editor's text
  ## (the window's own when empty): a line past its end is not annotated.
  result = @[]
  let layout = computeFlowLayout(window, locationTicks, selectedIterations)
  let lineCount =
    if sourceLines.len > 0: sourceLines.len else: window.sourceLines.len
  for lineIndex in 0 ..< layout.lines.len:
    # By position: `for line in` copies each line's labels on the JS backend.
    template line: untyped = layout.lines[lineIndex]
    if line.labels.len == 0 or line.line < 1 or line.line > lineCount:
      continue
    let lineText =
      if sourceLines.len > 0: sourceLines[line.line - 1]
      else: window.lineText(line.line)
    var chips: seq[ReviewValueChip] = @[]
    for label in keptLabels(line.labels, lineText):
      chips.add(chipOfLabel(label))
    if chips.len == 0:
      continue
    var annotation = ReviewValueAnnotation(
      modelLine: line.line, sourceLine: line.line,
      stepCount: line.labels[0].stepCount,
      loop: line.loopIndex, iteration: line.iteration,
      values: chips, columns: @[])
    if line.loopIndex > 0 and line.loopIndex < window.loops.len:
      let total = window.loops[line.loopIndex].iterationSteps.len
      # A few passes before the selected one, so it is not always the table's
      # first column: on a loop's last pass that would be its only one.
      var iteration = max(line.iteration - EditorTimelinePassesBefore,
                          FirstIterationIndex)
      while iteration < total and annotation.columns.len < max(1, maxColumns):
        let stepIndex = iterationStepAt(window, line.loopIndex, iteration, line.line)
        annotation.columns.add(ReviewValueColumn(
          iteration: iteration,
          stepCount:
            if stepIndex == NoStep: -1 else: window.steps[stepIndex].stepCount,
          selected: iteration == line.iteration,
          values:
            if stepIndex == NoStep: @[] else: chipsOfStep(window, stepIndex, lineText)))
        inc iteration
    else:
      annotation.columns.add(ReviewValueColumn(
        iteration: -1, stepCount: annotation.stepCount,
        selected: true, values: chips))
    result.add(annotation)
