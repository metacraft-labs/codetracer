## Pure agent-diff -> LiveDiff / DeepReview dataset builder.
##
## Powers genuine LiveDiff visualization when the user clicks "Unified diff"
## from the Agent Activity panel:
##
##   1. `computeDiffHunks`: computes minimal LCS line-level diff hunks with
##      surrounding context lines (`context`, `removed`, `added`), replacing
##      the naive "remove every old line + add every new line" dump that
##      painted the entire modified file green.
##   2. `adaptFlowWindowToDeepReview` & `adaptFlowWindowsToDeepReview`: adapts
##      ALL recorded invocations of every function in a file from the active
##      session's trace (`FlowLayoutWindow`s with steps, loops, branches,
##      runtime variable values, executed lines) into multi-invocation
##      `AdaptedFlowFunction(callCount: N)`, `AdaptedFlowLoop`, per-invocation
##      `AdaptedDeepReviewFlow`, `AdaptedBranchInfo`, and merged
##      `AdaptedLineCoverage` records so `UnifiedDiffComponent`'s
##      `.review-invocation-selector` genuinely switches between real calls.
##   3. `planLiveDiffFlowDecorations`: combines executed/skipped line markers
##      with per-condition inline green/red highlights (`flow_condition_highlight`)
##      and untaken branch dimming (`line-flow-skip`) per selected invocation.
##   4. `collectLiveDiffChangedChips`: tracks per-slot inline value changes
##      (`flow_value_change_tracker`) across invocation/iteration switches so
##      ONLY changed inline value chips flash `.ct-omni-value-changed`.
##
## Deliberately has no DOM/JS imports so it compiles on both C and JS backends
## and can be unit-tested headlessly.

import std/[algorithm, sets, strutils, tables]
import ../viewmodel/viewmodels/flow_layout
import ../viewmodel/viewmodels/diff_document
import ../viewmodel/viewmodels/review_flow_overlay
import ./flow_line_styles
import ./flow_condition_highlight
import ./flow_value_change_tracker
import ./review_flow_adapter

type
  DiffEditKind* = enum
    dekContext = "context"
    dekRemoved = "removed"
    dekAdded = "added"

  DiffEditLine* = object
    kind*: DiffEditKind
    content*: string
    oldLine*: int   ## 1-based line in original, or 0 for added lines
    newLine*: int   ## 1-based line in modified, or 0 for removed lines

  ComputedDiffHunk* = object
    oldStart*: int
    oldCount*: int
    newStart*: int
    newCount*: int
    lines*: seq[DiffEditLine]

  ComputedDiffResult* = object
    hunks*: seq[ComputedDiffHunk]
    linesAdded*: int
    linesRemoved*: int

  AdaptedFlowValue* = object
    name*: string
    value*: string
    kind*: string
    truncated*: bool

  AdaptedFlowStep* = object
    line*: int
    stepCount*: int
    rrTicks*: int
    loopId*: int
    iteration*: int
    values*: seq[AdaptedFlowValue]

  AdaptedFlowLoop* = object
    loopId*: int
    headerLine*: int
    startLine*: int
    endLine*: int
    totalIterations*: int

  AdaptedFlowFunction* = object
    name*: string
    startLine*: int
    endLine*: int
    callCount*: int
    executionCount*: int

  AdaptedLineCoverage* = object
    line*: int
    executionCount*: int
    executed*: bool

  AdaptedBranchInfo* = object
    headerLine*: int
    taken*: bool
    hasExtent*: bool
    firstLine*: int
    lastLine*: int

  AdaptedDeepReviewFlow* = object
    functions*: seq[AdaptedFlowFunction]
    loops*: seq[AdaptedFlowLoop]
    steps*: seq[AdaptedFlowStep]
    functionKey*: string
    executionIndex*: int
    firstStepRRTicks*: int
    branches*: seq[AdaptedBranchInfo]
    coverage*: seq[AdaptedLineCoverage]

  AdaptedFileFlowCollection* = object
    functions*: seq[AdaptedFlowFunction]
    loops*: seq[AdaptedFlowLoop]
    invocations*: seq[AdaptedDeepReviewFlow]
    coverage*: seq[AdaptedLineCoverage]

proc splitDiffLines(text: string): seq[string] =
  if text.len == 0:
    return @[]
  result = text.splitLines()
  # Drop single trailing empty element created by a terminating newline so
  # line counts match git/unified diff conventions.
  if result.len > 0 and result[^1].len == 0 and text.endsWith("\n"):
    result.setLen(result.len - 1)

proc computeLineEdits*(original, modified: string): seq[DiffEditLine] =
  ## Compute minimal line-level edit script between `original` and `modified`
  ## using common-prefix/suffix trimming + exact LCS DP (with fallback for
  ## very large files).
  let a = splitDiffLines(original)
  let b = splitDiffLines(modified)

  var prefix = 0
  while prefix < a.len and prefix < b.len and a[prefix] == b[prefix]:
    inc prefix

  var suffix = 0
  while suffix < (a.len - prefix) and suffix < (b.len - prefix) and
        a[a.len - 1 - suffix] == b[b.len - 1 - suffix]:
    inc suffix

  result = newSeqOfCap[DiffEditLine](a.len + b.len)
  for i in 0 ..< prefix:
    result.add(DiffEditLine(
      kind: dekContext, content: a[i], oldLine: i + 1, newLine: i + 1))

  let midA = a.len - prefix - suffix
  let midB = b.len - prefix - suffix

  if midA == 0:
    for j in 0 ..< midB:
      result.add(DiffEditLine(
        kind: dekAdded, content: b[prefix + j], oldLine: 0, newLine: prefix + j + 1))
  elif midB == 0:
    for i in 0 ..< midA:
      result.add(DiffEditLine(
        kind: dekRemoved, content: a[prefix + i], oldLine: prefix + i + 1, newLine: 0))
  elif midA * midB <= 250_000:
    # Exact LCS dynamic programming table on the trimmed middle slice.
    let cols = midB + 1
    var dp = newSeq[int]((midA + 1) * cols)
    for i in countdown(midA - 1, 0):
      for j in countdown(midB - 1, 0):
        if a[prefix + i] == b[prefix + j]:
          dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1
        else:
          let down = dp[(i + 1) * cols + j]
          let right = dp[i * cols + (j + 1)]
          dp[i * cols + j] = if down >= right: down else: right

    var i = 0
    var j = 0
    while i < midA and j < midB:
      if a[prefix + i] == b[prefix + j]:
        result.add(DiffEditLine(
          kind: dekContext, content: a[prefix + i],
          oldLine: prefix + i + 1, newLine: prefix + j + 1))
        inc i
        inc j
      elif dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)]:
        result.add(DiffEditLine(
          kind: dekRemoved, content: a[prefix + i],
          oldLine: prefix + i + 1, newLine: 0))
        inc i
      else:
        result.add(DiffEditLine(
          kind: dekAdded, content: b[prefix + j],
          oldLine: 0, newLine: prefix + j + 1))
        inc j
    while i < midA:
      result.add(DiffEditLine(
        kind: dekRemoved, content: a[prefix + i],
        oldLine: prefix + i + 1, newLine: 0))
      inc i
    while j < midB:
      result.add(DiffEditLine(
        kind: dekAdded, content: b[prefix + j],
        oldLine: 0, newLine: prefix + j + 1))
      inc j
  else:
    for i in 0 ..< midA:
      result.add(DiffEditLine(
        kind: dekRemoved, content: a[prefix + i],
        oldLine: prefix + i + 1, newLine: 0))
    for j in 0 ..< midB:
      result.add(DiffEditLine(
        kind: dekAdded, content: b[prefix + j],
        oldLine: 0, newLine: prefix + j + 1))

  for k in 0 ..< suffix:
    let ai = a.len - suffix + k
    let bi = b.len - suffix + k
    result.add(DiffEditLine(
      kind: dekContext, content: a[ai], oldLine: ai + 1, newLine: bi + 1))

proc computeDiffHunks*(original, modified: string;
                       contextLines = 3): ComputedDiffResult =
  ## Group line edits into standard unified-diff hunks with `contextLines` of
  ## unchanged context around each change cluster.
  let edits = computeLineEdits(original, modified)
  result = ComputedDiffResult(hunks: @[], linesAdded: 0, linesRemoved: 0)
  if edits.len == 0:
    return

  var changeIndices: seq[int] = @[]
  for idx, e in edits:
    case e.kind
    of dekAdded:
      inc result.linesAdded
      changeIndices.add(idx)
    of dekRemoved:
      inc result.linesRemoved
      changeIndices.add(idx)
    of dekContext:
      discard

  if changeIndices.len == 0:
    return

  # Merge overlapping context windows around change indices.
  var ranges: seq[tuple[s, e: int]] = @[]
  for ci in changeIndices:
    let s = max(0, ci - contextLines)
    let e = min(edits.len - 1, ci + contextLines)
    if ranges.len > 0 and s <= ranges[^1].e + 1:
      ranges[^1].e = max(ranges[^1].e, e)
    else:
      ranges.add((s, e))

  for r in ranges:
    var hunkLines: seq[DiffEditLine] = @[]
    var oldStart = 0
    var newStart = 0
    var oldCount = 0
    var newCount = 0
    for idx in r.s .. r.e:
      let e = edits[idx]
      hunkLines.add(e)
      if e.oldLine > 0:
        if oldStart == 0: oldStart = e.oldLine
        inc oldCount
      if e.newLine > 0:
        if newStart == 0: newStart = e.newLine
        inc newCount
    if oldStart == 0: oldStart = 1
    if newStart == 0: newStart = 1
    result.hunks.add(ComputedDiffHunk(
      oldStart: oldStart,
      oldCount: oldCount,
      newStart: newStart,
      newCount: newCount,
      lines: hunkLines,
    ))

proc pathsMatchForReview*(candidate, target: string): bool =
  ## Match a Flow window path against an agent diff path (handles absolute vs
  ## workspace-relative paths cleanly).
  let a = candidate.replace('\\', '/').strip()
  let b = target.replace('\\', '/').strip()
  if a.len == 0 or b.len == 0:
    return false
  if a == b:
    return true
  if a.endsWith("/" & b) or b.endsWith("/" & a):
    return true
  let aSlash = a.rfind('/')
  let bSlash = b.rfind('/')
  let aBase = if aSlash >= 0: a[aSlash + 1 .. ^1] else: a
  let bBase = if bSlash >= 0: b[bSlash + 1 .. ^1] else: b
  aBase.len > 0 and aBase == bBase

proc windowFirstStepRRTicks*(win: FlowLayoutWindow): int =
  ## Earliest positive `rrTicks` recorded among `win.steps`, falling back to
  ## `win.rrTicks`. Two windows loaded from different stops inside the SAME
  ## function invocation share the same entry step tick, whereas distinct
  ## invocations of that function have distinct entry ticks.
  result = 0
  for st in win.steps:
    if st.rrTicks > 0 and (result <= 0 or st.rrTicks < result):
      result = st.rrTicks
  if result <= 0:
    result = win.rrTicks

proc invocationIdentityKey*(win: FlowLayoutWindow): string =
  ## Stable per-invocation deduplication key for a `FlowLayoutWindow`.
  ## Deduplicates repeated copies of the same call (e.g. from `FlowVM` and an
  ## open editor tab) while preserving distinct calls to the same function.
  let fnName =
    if win.functionName.len > 0: win.functionName
    else: "recorded_trace"
  let entryTick = windowFirstStepRRTicks(win)
  if entryTick > 0:
    return fnName & ":" & $win.location.functionFirst & ":" &
      $win.location.functionLast & "@" & $entryTick
  if win.key.len > 0:
    return fnName & "#" & win.key
  fnName & ":" & $win.location.functionFirst & ":" & $win.location.functionLast &
    ":steps=" & $win.steps.len

proc inferValueKind(text: string): string =
  let t = text.strip()
  if t.len == 0:
    return "raw"
  if t == "true" or t == "false":
    return "bool"
  if t.len >= 2 and t[0] == '"' and t[^1] == '"':
    return "string"
  var allDigits = true
  var sawDot = false
  for i, c in t:
    if i == 0 and c == '-' and t.len > 1:
      continue
    if c == '.' and not sawDot:
      sawDot = true
      continue
    if c notin {'0'..'9'}:
      allDigits = false
      break
  if allDigits:
    return if sawDot: "float" else: "int"
  "raw"

proc extractWindowBranches(window: FlowLayoutWindow): seq[AdaptedBranchInfo] =
  ## Flatten `window.branchesTaken` across all loops/iterations into per-header
  ## `AdaptedBranchInfo` entries. `Taken` (ordinal 1) outranks `NotTaken` (2)
  ## across loop iterations, matching `common/flow_line_rule.branchStateAnywhere`.
  const
    BranchTakenOrd = 1
    BranchNotTakenOrd = 2
  var states = initTable[int, bool]()
  var extents = initTable[int, FlowBranchExtent]()
  for group in window.branchesTaken:
    for cell in group:
      for header, ordVal in cell.table:
        if ordVal == BranchTakenOrd:
          states[header] = true
        elif ordVal == BranchNotTakenOrd:
          if not states.hasKey(header):
            states[header] = false
      for header, ext in cell.extents:
        if ext.firstLine > 0 and ext.lastLine >= ext.firstLine:
          if not extents.hasKey(header):
            extents[header] = ext
  var headers: seq[int] = @[]
  for header in states.keys:
    headers.add(header)
  headers.sort()
  result = @[]
  for header in headers:
    let hasExt = extents.hasKey(header)
    let ext = if hasExt: extents[header] else: FlowBranchExtent()
    result.add(AdaptedBranchInfo(
      headerLine: header,
      taken: states[header],
      hasExtent: hasExt,
      firstLine: ext.firstLine,
      lastLine: ext.lastLine,
    ))

proc adaptFlowWindowToDeepReview*(window: FlowLayoutWindow;
                                  executionIndex = 0): AdaptedDeepReviewFlow =
  ## Convert a live `FlowLayoutWindow` from the active recorded trace into
  ## DeepReview flow/function/loop/branch/coverage structures.
  let fnName =
    if window.functionName.len > 0: window.functionName
    else: "recorded_trace"
  result = AdaptedDeepReviewFlow(
    functions: @[],
    loops: @[],
    steps: @[],
    functionKey: fnName,
    executionIndex: executionIndex,
    firstStepRRTicks: windowFirstStepRRTicks(window),
    branches: extractWindowBranches(window),
    coverage: @[],
  )

  var minLine = window.location.functionFirst
  var maxLine = window.location.functionLast
  var lineHits = initTable[int, int]()

  for step in window.steps:
    if step.line <= 0:
      continue
    if minLine <= 0 or step.line < minLine:
      minLine = step.line
    if step.line > maxLine:
      maxLine = step.line
    lineHits[step.line] = lineHits.getOrDefault(step.line, 0) + 1

    # Merge before/after values into per-step captured values (preferring the
    # post-step `after` value when both exist, or rendering `before => after`
    # when a variable changed on that line).
    var seenNames: seq[string] = @[]
    var vals: seq[AdaptedFlowValue] = @[]

    proc findVal(list: seq[FlowValueText]; name: string): tuple[found: bool, v: FlowValueText] =
      for item in list:
        if item.expression == name:
          return (true, item)
      (false, FlowValueText())

    var orderedNames: seq[string] = @[]
    for name in step.exprOrder:
      if name.len > 0 and name notin orderedNames:
        orderedNames.add(name)
    for item in step.afterValues:
      if item.expression.len > 0 and item.expression notin orderedNames:
        orderedNames.add(item.expression)
    for item in step.beforeValues:
      if item.expression.len > 0 and item.expression notin orderedNames:
        orderedNames.add(item.expression)

    for name in orderedNames:
      if name in seenNames:
        continue
      let beforeHit = findVal(step.beforeValues, name)
      let afterHit = findVal(step.afterValues, name)
      var rendered = ""
      var trunc = false
      if afterHit.found and (not afterHit.v.value.isNil or afterHit.v.text.len > 0):
        let afterTxt = textOf(afterHit.v)
        trunc = truncatedOf(afterHit.v)
        if beforeHit.found and (not beforeHit.v.value.isNil or beforeHit.v.text.len > 0):
          let beforeTxt = textOf(beforeHit.v)
          if beforeTxt.len > 0 and afterTxt.len > 0 and beforeTxt != afterTxt:
            rendered = beforeTxt & " => " & afterTxt
          else:
            rendered = afterTxt
        else:
          rendered = afterTxt
      elif beforeHit.found and (not beforeHit.v.value.isNil or beforeHit.v.text.len > 0):
        rendered = textOf(beforeHit.v)
        trunc = truncatedOf(beforeHit.v)
      if rendered.len > 0:
        seenNames.add(name)
        vals.add(AdaptedFlowValue(
          name: name,
          value: rendered,
          kind: inferValueKind(rendered),
          truncated: trunc,
        ))

    if not step.afterReturn.value.isNil or step.afterReturn.text.len > 0:
      let retTxt = textOf(step.afterReturn)
      if retTxt.len > 0:
        vals.add(AdaptedFlowValue(
          name: "return",
          value: retTxt,
          kind: inferValueKind(retTxt),
          truncated: truncatedOf(step.afterReturn),
        ))

    result.steps.add(AdaptedFlowStep(
      line: step.line,
      stepCount: step.stepCount,
      rrTicks: step.rrTicks,
      loopId: if step.loopIndex > 0: step.loopIndex else: -1,
      iteration: step.iteration,
      values: vals,
    ))

  for line in window.relevantStepCount:
    if line > 0 and not lineHits.hasKey(line):
      lineHits[line] = 1
      if minLine <= 0 or line < minLine: minLine = line
      if line > maxLine: maxLine = line

  if minLine > 0 and maxLine >= minLine:
    result.functions.add(AdaptedFlowFunction(
      name: fnName,
      startLine: minLine,
      endLine: maxLine,
      callCount: 1,
      executionCount: max(1, result.steps.len),
    ))
    for ln in minLine .. maxLine:
      let hits = lineHits.getOrDefault(ln, 0)
      result.coverage.add(AdaptedLineCoverage(
        line: ln,
        executionCount: hits,
        executed: hits > 0,
      ))

  for loopIdx in 1 ..< window.loops.len:
    let lp = window.loops[loopIdx]
    if lp.first <= 0 and lp.registeredLine <= 0:
      continue
    let header = if lp.registeredLine > 0: lp.registeredLine else: lp.first
    let startLn = if lp.first > 0: lp.first else: header
    let endLn = if lp.last >= startLn: lp.last else: startLn
    # Count distinct executed body iterations from steps in this loop so the
    # DeepReview loop selector matches the main editor's iteration count
    # (avoiding off-by-one from trailing loop-exit checks in `iterationSteps`).
    var distinctIters: seq[int] = @[]
    for st in window.steps:
      if st.loopIndex == loopIdx and st.iteration >= 0 and
         st.line >= startLn and st.line <= endLn:
        if st.iteration notin distinctIters:
          distinctIters.add(st.iteration)
    let totalIters =
      if distinctIters.len > 0: distinctIters.len
      elif lp.iteration > 0: lp.iteration
      else: max(1, lp.iterationSteps.len)
    result.loops.add(AdaptedFlowLoop(
      loopId: loopIdx,
      headerLine: header,
      startLine: startLn,
      endLine: endLn,
      totalIterations: max(1, totalIters),
    ))

proc lineContainsFnDecl(lines: seq[string]; lineNo: int; fnName: string): bool =
  if lineNo < 1 or lineNo > lines.len or fnName.len == 0:
    return false
  # Strip module qualifiers like `settlement::settle_batch` -> `settle_batch`.
  let sep = fnName.rfind("::")
  let baseName = if sep >= 0: fnName[sep + 2 .. ^1] else: fnName
  baseName.len > 0 and lines[lineNo - 1].contains(baseName)

proc lineLooksLikeLoopHeader(lines: seq[string]; lineNo: int): bool =
  if lineNo < 1 or lineNo > lines.len:
    return false
  let t = lines[lineNo - 1].strip()
  t.startsWith("for ") or t.startsWith("while ") or t.startsWith("loop")

proc alignAdaptedFlowToModified*(adapted: AdaptedDeepReviewFlow;
                                 original, modified: string): AdaptedDeepReviewFlow =
  ## Ensure DeepReview trace line numbers align with `modified` (`newLine`s)
  ## whether the active trace was recorded on `modified` (post-edit re-record)
  ## or still comes from `original` (pre-edit recording).
  ##
  ## If the active trace matches `original` rather than `modified`, every line
  ## reference is remapped through the exact LCS context-line mapping
  ## (`oldLine -> newLine`), and steps/coverage from removed/rewritten lines
  ## are dropped so stale pre-edit values are never stamped onto newly added
  ## code.
  if original == modified:
    return adapted
  let origLines = splitDiffLines(original)
  let modLines = splitDiffLines(modified)

  var origScore = 0
  var modScore = 0
  for fn in adapted.functions:
    if lineContainsFnDecl(origLines, fn.startLine, fn.name): inc origScore, 3
    if lineContainsFnDecl(modLines, fn.startLine, fn.name): inc modScore, 3
  for lp in adapted.loops:
    if lineLooksLikeLoopHeader(origLines, lp.headerLine): inc origScore, 2
    if lineLooksLikeLoopHeader(modLines, lp.headerLine): inc modScore, 2

  # If the trace already matches `modified` (or there is no stronger match to
  # `original`), keep all post-edit line numbers 1:1.
  if origScore <= modScore:
    return adapted

  let edits = computeLineEdits(original, modified)
  var oldToNew = initTable[int, int]()
  for e in edits:
    if e.kind == dekContext and e.oldLine > 0 and e.newLine > 0:
      oldToNew[e.oldLine] = e.newLine

  proc remapSpanStart(a, b: int): int =
    for ln in a .. b:
      if oldToNew.hasKey(ln):
        return oldToNew[ln]
    0

  proc remapSpanEnd(a, b: int): int =
    for ln in countdown(b, a):
      if oldToNew.hasKey(ln):
        return oldToNew[ln]
    0

  result = AdaptedDeepReviewFlow(
    functions: @[],
    loops: @[],
    steps: @[],
    functionKey: adapted.functionKey,
    executionIndex: adapted.executionIndex,
    firstStepRRTicks: adapted.firstStepRRTicks,
    branches: @[],
    coverage: @[],
  )

  for fn in adapted.functions:
    let ns = remapSpanStart(fn.startLine, fn.endLine)
    let ne = remapSpanEnd(fn.startLine, fn.endLine)
    if ns > 0 and ne >= ns:
      var mappedFn = fn
      mappedFn.startLine = ns
      mappedFn.endLine = ne
      result.functions.add(mappedFn)

  for lp in adapted.loops:
    let nh =
      if oldToNew.hasKey(lp.headerLine): oldToNew[lp.headerLine]
      else: remapSpanStart(lp.startLine, lp.endLine)
    let ns = remapSpanStart(lp.startLine, lp.endLine)
    let ne = remapSpanEnd(lp.startLine, lp.endLine)
    if nh > 0 and ns > 0 and ne >= ns:
      var mappedLp = lp
      mappedLp.headerLine = nh
      mappedLp.startLine = ns
      mappedLp.endLine = ne
      result.loops.add(mappedLp)

  for st in adapted.steps:
    if oldToNew.hasKey(st.line):
      var mappedSt = st
      mappedSt.line = oldToNew[st.line]
      result.steps.add(mappedSt)

  for br in adapted.branches:
    if oldToNew.hasKey(br.headerLine):
      var mappedBr = br
      mappedBr.headerLine = oldToNew[br.headerLine]
      if br.hasExtent:
        let ns = remapSpanStart(br.firstLine, br.lastLine)
        let ne = remapSpanEnd(br.firstLine, br.lastLine)
        if ns > 0 and ne >= ns:
          mappedBr.firstLine = ns
          mappedBr.lastLine = ne
        else:
          mappedBr.hasExtent = false
          mappedBr.firstLine = 0
          mappedBr.lastLine = 0
      result.branches.add(mappedBr)

  for cov in adapted.coverage:
    if oldToNew.hasKey(cov.line):
      var mappedCov = cov
      mappedCov.line = oldToNew[cov.line]
      result.coverage.add(mappedCov)

# ---------------------------------------------------------------------------
# Source-aware branch extent inference & multi-invocation aggregation
# ---------------------------------------------------------------------------

proc stripCodeForBraces(line: string): string =
  ## Strip string literals and `//` / `#` line comments so brace counting is
  ## unaffected by braces inside strings or comments.
  result = newStringOfCap(line.len)
  var inSingle = false
  var inDouble = false
  var escaped = false
  var i = 0
  while i < line.len:
    let c = line[i]
    if escaped:
      escaped = false
      inc i
      continue
    if (inSingle or inDouble) and c == '\\':
      escaped = true
      inc i
      continue
    if c == '"' and not inSingle:
      inDouble = not inDouble
      inc i
      continue
    if c == '\'' and not inDouble:
      if inSingle:
        inSingle = false
      elif i + 2 < line.len and (line[i + 2] == '\'' or (line[i + 1] == '\\' and i + 3 < line.len and line[i + 3] == '\'')):
        inSingle = true
      inc i
      continue
    if not inSingle and not inDouble:
      if c == '/' and i + 1 < line.len and line[i + 1] == '/':
        break
      if c == '#':
        break
      result.add(c)
    inc i

proc startsWithBranchKind(code: string): tuple[kind: string, opensBrace: bool] =
  ## Classify a stripped line into `"if"`, `"else-if"`, `"else"`, or `""`.
  var s = code.strip()
  while s.len > 0 and s[0] in {'}', ' ', '\t'}:
    s = s[1 .. ^1].strip()
  if s.len == 0:
    return ("", false)
  let opensBrace = s.endsWith("{")
  if s.startsWith("else if ") or s.startsWith("else if(") or
     s.startsWith("elif ") or s.startsWith("elif("):
    return ("else-if", opensBrace)
  if s == "else" or s == "else{" or s.startsWith("else ") or s.startsWith("else{") or s.startsWith("else:"):
    return ("else", opensBrace)
  if s.startsWith("if ") or s.startsWith("if("):
    return ("if", opensBrace)
  ("", false)

proc findBraceBlockCloseLine(sourceLines: Table[int, string];
                             headerLine, maxLine: int): int =
  ## Given a brace-opening header line `headerLine` (1-based), return the
  ## 1-based line containing the matching closing `}`, or 0 if not found.
  var depth = 0
  var started = false
  for ln in headerLine .. maxLine:
    if not sourceLines.hasKey(ln):
      continue
    let clean = stripCodeForBraces(sourceLines[ln])
    # For `} else {`, ignore leading `}` before the opening `{` on `headerLine`.
    var i = 0
    if ln == headerLine:
      while i < clean.len and clean[i] in {'}', ' ', '\t'}:
        inc i
    while i < clean.len:
      if clean[i] == '{':
        inc depth
        started = true
      elif clean[i] == '}':
        if started:
          dec depth
          if depth == 0:
            return ln
      inc i
  0

proc inferBranchInfoFromSourceAndSteps*(
    sourceByLine: Table[int, string];
    startLine, endLine: int;
    executedLines: HashSet[int];
    existingBranches: openArray[AdaptedBranchInfo] = []): seq[AdaptedBranchInfo] =
  ## Merge authoritative `existingBranches` (from `FlowLayoutWindow.branchesTaken`)
  ## with exact brace-block `if` / `else if` / `else` arm extents derived from
  ## `sourceByLine` and `executedLines`.
  ##
  ## Preserves every authoritative branch state while filling in missing `else`
  ## or `if` arm extents so untaken branches always dim cleanly per invocation.
  var byHeader = initTable[int, AdaptedBranchInfo]()
  for br in existingBranches:
    if br.headerLine > 0:
      var cleaned = br
      # Never dim a bare closing-brace line at the end of a backend branch extent.
      while cleaned.hasExtent and cleaned.lastLine > cleaned.firstLine and
            sourceByLine.hasKey(cleaned.lastLine) and
            stripCodeForBraces(sourceByLine[cleaned.lastLine]).strip() == "}":
        dec cleaned.lastLine
      if cleaned.hasExtent and cleaned.lastLine == cleaned.firstLine and
         sourceByLine.hasKey(cleaned.lastLine) and
         stripCodeForBraces(sourceByLine[cleaned.lastLine]).strip() == "}":
        cleaned.hasExtent = false
      byHeader[cleaned.headerLine] = cleaned

  if startLine > 0 and endLine >= startLine:
    # Track whether the enclosing `if` chain ending on line `closeLine` was
    # reached AND whether any earlier arm in that chain was taken.
    var reachedChainEnd = initTable[int, bool]()
    var chainTakenEnd = initTable[int, bool]()
    for ln in startLine .. endLine:
      if not sourceByLine.hasKey(ln):
        continue
      let clean = stripCodeForBraces(sourceByLine[ln])
      let (bKind, opensBrace) = startsWithBranchKind(clean)
      if bKind.len == 0 or not opensBrace:
        continue
      let closeLn = findBraceBlockCloseLine(sourceByLine, ln, endLine)
      if closeLn <= ln:
        continue
      let bodyFirst = ln + 1
      let bodyLast = closeLn - 1
      let hasBody = bodyFirst <= bodyLast
      var bodyHit = false
      if hasBody:
        for bLn in bodyFirst .. bodyLast:
          if bLn in executedLines:
            bodyHit = true
            break
      let headerHit = ln in executedLines
      let prevChainReached =
        (bKind == "else" or bKind == "else-if") and
        (reachedChainEnd.getOrDefault(ln, false) or
         reachedChainEnd.getOrDefault(ln - 1, false))
      let prevChainTaken =
        (bKind == "else" or bKind == "else-if") and
        (chainTakenEnd.getOrDefault(ln, false) or
         chainTakenEnd.getOrDefault(ln - 1, false))
      let reached = headerHit or bodyHit or prevChainReached or byHeader.hasKey(ln)
      if reached:
        # For a plain `else` whose preceding `if`/`else if` chain was reached
        # and NOT taken, control MUST have entered `else` even when the body
        # is a constant return literal (`else { false }`) with no debug step.
        var armTaken = bodyHit
        if bKind == "else" and prevChainReached and not prevChainTaken:
          armTaken = true
        elif byHeader.hasKey(ln):
          armTaken = byHeader[ln].taken or bodyHit

        reachedChainEnd[closeLn] = true
        chainTakenEnd[closeLn] =
          if bKind == "if": armTaken
          else: (prevChainTaken or armTaken)

        if byHeader.hasKey(ln):
          var existing = byHeader[ln]
          existing.taken = armTaken
          if not existing.hasExtent and hasBody:
            existing.hasExtent = true
            existing.firstLine = bodyFirst
            existing.lastLine = bodyLast
          byHeader[ln] = existing
        else:
          byHeader[ln] = AdaptedBranchInfo(
            headerLine: ln,
            taken: armTaken,
            hasExtent: hasBody,
            firstLine: if hasBody: bodyFirst else: 0,
            lastLine: if hasBody: bodyLast else: 0,
          )

  var headers: seq[int] = @[]
  for h in byHeader.keys:
    headers.add(h)
  headers.sort()
  result = @[]
  for h in headers:
    result.add(byHeader[h])

proc adaptFlowWindowsToDeepReview*(windows: openArray[FlowLayoutWindow];
                                   original, modified: string):
    AdaptedFileFlowCollection =
  ## Aggregate ALL recorded `FlowLayoutWindow` invocations for a modified file
  ## into a single multi-invocation `AdaptedFileFlowCollection`:
  ##   * Deduplicates identical invocations via `invocationIdentityKey`.
  ##   * Orders invocations chronologically by entry `rrTicks`.
  ##   * Groups invocations per function, populating real `callCount = N` and
  ##     per-function `executionIndex = 0 .. N-1`.
  ##   * Remaps loop IDs cleanly across functions without collisions.
  ##   * Infers exact per-invocation branch states/extents against `modified`.
  result = AdaptedFileFlowCollection(
    functions: @[],
    loops: @[],
    invocations: @[],
    coverage: @[],
  )
  if windows.len == 0:
    return

  var seenKeys = initHashSet[string]()
  var uniqueWins: seq[tuple[tick: int, order: int, win: FlowLayoutWindow]] = @[]
  for idx, win in windows:
    if win.steps.len == 0 and win.relevantStepCount.len == 0:
      continue
    let key = invocationIdentityKey(win)
    if key in seenKeys:
      continue
    seenKeys.incl(key)
    uniqueWins.add((tick: windowFirstStepRRTicks(win), order: idx, win: win))

  if uniqueWins.len == 0:
    return

  uniqueWins.sort(proc(a, b: tuple[tick: int, order: int, win: FlowLayoutWindow]): int =
    let ta = if a.tick > 0: a.tick else: high(int)
    let tb = if b.tick > 0: b.tick else: high(int)
    result = cmp(ta, tb)
    if result == 0:
      result = cmp(a.order, b.order)
  )

  let modLines = splitDiffLines(modified)
  var sourceByLine = initTable[int, string]()
  for idx, text in modLines:
    sourceByLine[idx + 1] = text

  var fnIndexByName = initTable[string, int]()
  var fnCallCounter = initTable[string, int]()
  var loopIdByKey = initTable[string, int]()
  var loopById = initTable[int, AdaptedFlowLoop]()
  var nextLoopId = 1
  var lineHits = initTable[int, int]()

  for entry in uniqueWins:
    let rawAdapted = adaptFlowWindowToDeepReview(entry.win, executionIndex = 0)
    var aligned = alignAdaptedFlowToModified(rawAdapted, original, modified)
    let fnKey = aligned.functionKey
    let execIdx = fnCallCounter.getOrDefault(fnKey, 0)
    fnCallCounter[fnKey] = execIdx + 1
    aligned.executionIndex = execIdx

    # Remap local loop IDs to file-wide consistent loop IDs keyed by
    # `(functionKey, headerLine)` so two functions' loops never collide.
    var localToGlobalLoop = initTable[int, int]()
    var remappedLoops: seq[AdaptedFlowLoop] = @[]
    for lp in aligned.loops:
      let lpKey = fnKey & ":" & $lp.headerLine
      var globalId = loopIdByKey.getOrDefault(lpKey, 0)
      if globalId == 0:
        globalId = nextLoopId
        inc nextLoopId
        loopIdByKey[lpKey] = globalId
      localToGlobalLoop[lp.loopId] = globalId
      var mappedLp = lp
      mappedLp.loopId = globalId
      remappedLoops.add(mappedLp)
      if loopById.hasKey(globalId):
        var aggLp = loopById[globalId]
        aggLp.totalIterations = max(aggLp.totalIterations, mappedLp.totalIterations)
        if mappedLp.startLine > 0 and (aggLp.startLine <= 0 or mappedLp.startLine < aggLp.startLine):
          aggLp.startLine = mappedLp.startLine
        if mappedLp.endLine > aggLp.endLine:
          aggLp.endLine = mappedLp.endLine
        loopById[globalId] = aggLp
      else:
        loopById[globalId] = mappedLp
    aligned.loops = remappedLoops

    for i in 0 ..< aligned.steps.len:
      let oldLoopId = aligned.steps[i].loopId
      if oldLoopId > 0 and localToGlobalLoop.hasKey(oldLoopId):
        aligned.steps[i].loopId = localToGlobalLoop[oldLoopId]

    # Compute executed lines for this invocation and enrich branch extents.
    var execLines = initHashSet[int]()
    for st in aligned.steps:
      if st.line > 0:
        execLines.incl(st.line)
    for cov in aligned.coverage:
      if cov.executed and cov.line > 0:
        execLines.incl(cov.line)

    var fnStart = 0
    var fnEnd = 0
    for fn in aligned.functions:
      if fnStart == 0 or (fn.startLine > 0 and fn.startLine < fnStart):
        fnStart = fn.startLine
      if fn.endLine > fnEnd:
        fnEnd = fn.endLine
    aligned.branches = inferBranchInfoFromSourceAndSteps(
      sourceByLine, fnStart, fnEnd, execLines, aligned.branches)

    # Merge function coverage summary with real `callCount`.
    for fn in aligned.functions:
      if fnIndexByName.hasKey(fn.name):
        let idx = fnIndexByName[fn.name]
        result.functions[idx].callCount += 1
        result.functions[idx].executionCount += fn.executionCount
        if fn.startLine > 0 and (result.functions[idx].startLine <= 0 or fn.startLine < result.functions[idx].startLine):
          result.functions[idx].startLine = fn.startLine
        if fn.endLine > result.functions[idx].endLine:
          result.functions[idx].endLine = fn.endLine
      else:
        fnIndexByName[fn.name] = result.functions.len
        var firstFn = fn
        firstFn.callCount = 1
        result.functions.add(firstFn)

    for cov in aligned.coverage:
      if cov.line > 0:
        lineHits[cov.line] = lineHits.getOrDefault(cov.line, 0) + cov.executionCount

    result.invocations.add(aligned)

  # Emit sorted file-wide loops and line coverage.
  var loopIds: seq[int] = @[]
  for id in loopById.keys:
    loopIds.add(id)
  loopIds.sort()
  for id in loopIds:
    result.loops.add(loopById[id])

  var covLines: seq[int] = @[]
  for ln in lineHits.keys:
    covLines.add(ln)
  covLines.sort()
  for ln in covLines:
    let hits = lineHits[ln]
    result.coverage.add(AdaptedLineCoverage(
      line: ln,
      executionCount: hits,
      executed: hits > 0,
    ))

# ---------------------------------------------------------------------------
# Pure LiveDiff condition highlight + untaken-branch dimming + value flash
# ---------------------------------------------------------------------------

proc unwrapStepValueText(raw: string): string =
  ## When a step recorded `before => after`, return `after` for evaluating
  ## subsequent condition expressions.
  let arrowIdx = raw.rfind(" => ")
  if arrowIdx >= 0:
    raw[arrowIdx + 4 .. ^1].strip()
  else:
    raw.strip()

proc collectPlanVarValuesAtLine(plan: ReviewFlowPlan; targetLine: int;
                                iterations: openArray[(int, int)]):
    tuple[vars: Table[string, string], returnOutcome: int] =
  ## Gather the latest recorded variable values up to and including `targetLine`
  ## for the active loop iteration (if inside a loop) plus any outer variables.
  result.vars = initTable[string, string]()
  result.returnOutcome = 0
  let targetLoop = plan.loopAtLine(targetLine)
  let selectedIter =
    if targetLoop > 0: plan.selectedLoopIteration(targetLoop, iterations)
    else: -1

  for step in plan.steps:
    if step.position <= 0 or step.position > targetLine:
      continue
    if step.loop > 0:
      if step.loop != targetLoop or step.iteration != selectedIter:
        continue
    for v in step.values:
      if v.name == "return":
        if step.position == targetLine:
          let low = unwrapStepValueText(v.value).toLowerAscii()
          if low == "true": result.returnOutcome = 1
          elif low == "false": result.returnOutcome = -1
      elif v.name.len > 0 and v.value.len > 0:
        result.vars[v.name] = unwrapStepValueText(v.value)

proc planLiveDiffFlowDecorations*(
    doc: DiffDocument;
    fileIndex: int;
    plan: ReviewFlowPlan;
    iterations: openArray[(int, int)] = [];
    branches: openArray[AdaptedBranchInfo] = [];
    languageId: string = ""): seq[ReviewFlowDecoration] =
  ## Plan all inline Flow decorations for one displayed invocation inside
  ## LiveDiff (`UnifiedDiffComponent`):
  ##   * `.flow-cond-true` / `.flow-cond-false` / `.flow-cond-skipped` strictly
  ##     on exact condition expression columns (`isWholeLine: false`) for `if` /
  ##     `else if` / `elif` / `elsif` / `elseif` / `unless` / `while` headers
  ##     (including multi-line headers) and executed boolean comparisons.
  ##   * `.line-flow-skip` on untaken branch body lines so declined arms dim
  ##     out completely without painting any red/green background on `else`.
  ##   * `.line-flow-hit` on executed lines.
  result = @[]
  if not plan.found:
    return

  let effectiveLang =
    if languageId.len > 0: languageId
    else: plan.path

  var sourceByLine = initTable[int, string]()
  var minLine = high(int)
  var maxLine = 0
  for ln in doc.lines:
    if ln.fileIndex == fileIndex and ln.kind in {dlkAdded, dlkContext} and ln.newNumber > 0:
      sourceByLine[ln.newNumber] = ln.text
      if ln.newNumber < minLine: minLine = ln.newNumber
      if ln.newNumber > maxLine: maxLine = ln.newNumber

  var executedLines = initHashSet[int]()
  for pos in plan.relevantStepCount:
    if pos > 0:
      executedLines.incl(pos)
  for st in plan.steps:
    if st.position > 0:
      executedLines.incl(st.position)

  let effectiveBranches = inferBranchInfoFromSourceAndSteps(
    sourceByLine, plan.functionFirst, plan.functionLast, executedLines, branches)

  var branchByHeader = initTable[int, AdaptedBranchInfo]()
  for br in effectiveBranches:
    branchByHeader[br.headerLine] = br

  proc isDimmedLine(lineNo: int): bool =
    if lineNo in executedLines:
      return false
    var inUntaken = false
    for br in effectiveBranches:
      if br.hasExtent and lineNo >= br.firstLine and lineNo <= br.lastLine:
        if br.taken:
          return false
        inUntaken = true
    inUntaken

  # First pass: build the contiguous source window and determine per-header
  # branch outcomes and recorded variable maps, then run the shared multi-line
  # file-level condition highlight planner.
  var fileLines: seq[string] = @[]
  var fullMasked = ""
  var fullLineStarts: seq[int] = @[]
  let syntaxProfile = syntaxProfileFor(effectiveLang)
  if maxLine >= minLine and minLine > 0:
    fileLines = newSeq[string](maxLine - minLine + 1)
    for lineNo, txt in sourceByLine:
      fileLines[lineNo - minLine] = txt
    var joined = ""
    fullLineStarts = newSeq[int](fileLines.len)
    for idx, fl in fileLines:
      fullLineStarts[idx] = joined.len
      joined.add(fl)
      if idx < fileLines.high:
        joined.add('\n')
    fullMasked = maskComments(joined, syntaxProfile)

  var branchOutcomes = initTable[int, bool]()
  var varValuesByLine = initTable[int, Table[string, string]]()
  var conditionalHeaderLines = initHashSet[int]()

  for ln in doc.lines:
    if ln.fileIndex != fileIndex or ln.kind notin {dlkAdded, dlkContext}:
      continue
    let srcLine = ln.newNumber
    if srcLine <= 0:
      continue
    if plan.functionFirst > 0 and srcLine < plan.functionFirst:
      continue
    if plan.functionLast > 0 and srcLine > plan.functionLast:
      continue
    if isDimmedLine(srcLine):
      continue
    let wasExecuted = srcLine in executedLines
    let idx = srcLine - minLine
    let condFound =
      if idx >= 0 and idx < fileLines.len:
        let lStart = fullLineStarts[idx]
        extractConditionFromMasked(
          fullMasked, lStart, lStart + fileLines[idx].len, syntaxProfile).found
      else:
        extractConditionRange(ln.text, effectiveLang).found
    if condFound and (wasExecuted or branchByHeader.hasKey(srcLine)):
      conditionalHeaderLines.incl(srcLine)
      let (varValues, _) = collectPlanVarValuesAtLine(plan, srcLine, iterations)
      var branchTaken = false
      var hasDecision = false
      let loopIdx = plan.loopAtLine(srcLine)
      if loopIdx > 0 and branchByHeader.hasKey(srcLine):
        let br = branchByHeader[srcLine]
        let selIter = plan.selectedLoopIteration(loopIdx, iterations)
        if br.hasExtent:
          var iterBodyHit = false
          for bodyLn in br.firstLine .. br.lastLine:
            if plan.stepAtLineIteration(bodyLn, selIter) >= 0:
              iterBodyHit = true
              break
          branchTaken = iterBodyHit
          hasDecision = true
      if not hasDecision and branchByHeader.hasKey(srcLine):
        branchTaken = branchByHeader[srcLine].taken
        hasDecision = true
      if hasDecision:
        branchOutcomes[srcLine] = branchTaken
        varValuesByLine[srcLine] = varValues

  var condSpansByLine = initTable[int, seq[ConditionHighlightSpan]]()
  if branchOutcomes.len > 0 and fileLines.len > 0:
    condSpansByLine = computeFileConditionHighlights(
      fileLines, effectiveLang, branchOutcomes, varValuesByLine,
      firstLine = minLine)

  for i, line in doc.lines:
    if line.fileIndex != fileIndex:
      continue
    if line.kind notin {dlkAdded, dlkContext}:
      continue
    let srcLine = line.newNumber
    if srcLine <= 0:
      continue
    if plan.functionFirst > 0 and srcLine < plan.functionFirst:
      continue
    if plan.functionLast > 0 and srcLine > plan.functionLast:
      continue

    let modelLine = i + 1
    if isDimmedLine(srcLine):
      result.add(ReviewFlowDecoration(
        modelLine: modelLine,
        sourceLine: srcLine,
        inlineClassName: FlowLineSkipClass,
      ))
      continue

    let wasExecuted = srcLine in executedLines
    let hasPlannedCond = condSpansByLine.hasKey(srcLine)
    if hasPlannedCond:
      for span in condSpansByLine[srcLine]:
        result.add(ReviewFlowDecoration(
          modelLine: modelLine,
          sourceLine: srcLine,
          inlineClassName: conditionHighlightClass(span.kind),
          startColumn: span.startCol,
          endColumn: span.endCol,
        ))
    if srcLine in conditionalHeaderLines or hasPlannedCond:
      if wasExecuted:
        result.add(ReviewFlowDecoration(
          modelLine: modelLine,
          sourceLine: srcLine,
          inlineClassName: FlowLineHitClass,
        ))
      continue

    if wasExecuted:
      let (varValues, retOutcome) = collectPlanVarValuesAtLine(plan, srcLine, iterations)
      let exprSpans = computeBooleanExprHighlights(
        line.text, varValues = varValues, explicitOutcome = retOutcome,
        languageId = effectiveLang)
      for span in exprSpans:
        result.add(ReviewFlowDecoration(
          modelLine: modelLine,
          sourceLine: srcLine,
          inlineClassName: conditionHighlightClass(span.kind),
          startColumn: span.startCol,
          endColumn: span.endCol,
        ))
      result.add(ReviewFlowDecoration(
        modelLine: modelLine,
        sourceLine: srcLine,
        inlineClassName: FlowLineHitClass,
      ))

proc collectLiveDiffChangedChipDelays*(
    tracker: var FlowValueChangeTracker;
    filePath: string;
    annotations: openArray[ReviewValueAnnotation];
    nowMs: float = -1.0): Table[tuple[sourceLine: int, name: string], float] =
  ## Observe every rendered value chip in the active column of `annotations`
  ## against `tracker` and return a map from changed `(sourceLine, name)` slots
  ## to their elapsed animation milliseconds (`0.0` for fresh changes,
  ## `0.0 < elapsed < FlowValueFlashDurationMs` for mid-flight redraws).
  result = initTable[tuple[sourceLine: int, name: string], float]()
  if filePath.len == 0:
    return
  for ann in annotations:
    for col in ann.columns:
      if not col.selected:
        continue
      for chip in col.values:
        let elapsed = tracker.observeChipValueElapsed(
          filePath, ann.sourceLine, chip.name, chip.text, nowMs = nowMs)
        if elapsed >= 0.0:
          result[(sourceLine: ann.sourceLine, name: chip.name)] = elapsed

proc collectLiveDiffChangedChips*(
    tracker: var FlowValueChangeTracker;
    filePath: string;
    annotations: openArray[ReviewValueAnnotation];
    nowMs: float = -1.0): HashSet[tuple[sourceLine: int, name: string]] =
  ## Observe every rendered value chip in the active column of `annotations`
  ## against `tracker` and return ONLY the `(sourceLine, name)` slots whose
  ## value changed since the previous invocation/iteration render.
  result = initHashSet[tuple[sourceLine: int, name: string]]()
  for key in collectLiveDiffChangedChipDelays(tracker, filePath, annotations, nowMs).keys:
    result.incl(key)
