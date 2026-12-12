## Pure agent-diff -> DeepReview dataset builder.
##
## Powers genuine DeepReview visualization when the user clicks "Unified diff"
## from the Agent Activity panel:
##
##   1. `computeDiffHunks`: computes minimal LCS line-level diff hunks with
##      surrounding context lines (`context`, `removed`, `added`), replacing
##      the naive "remove every old line + add every new line" dump that
##      painted the entire modified file green.
##   2. `buildDeepReviewFlowFromWindow`: adapts an active recorded trace's
##      `FlowLayoutWindow` (steps, loops, runtime variable values, executed
##      lines) into `DeepReviewFunctionCoverage`, `DeepReviewLoop`,
##      `DeepReviewFunctionFlow`, and `DeepReviewLineCoverage` records so
##      `UnifiedDiffComponent`'s existing RV-5 / UD-3 pipeline draws real
##      executed/skipped line markers and inline Omniscience runtime values
##      right on the diff!
##
## Deliberately has no DOM/JS imports so it compiles on both C and JS backends
## and can be unit-tested headlessly.

import std/[strutils, tables]
import ../viewmodel/viewmodels/flow_layout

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

  AdaptedDeepReviewFlow* = object
    functions*: seq[AdaptedFlowFunction]
    loops*: seq[AdaptedFlowLoop]
    steps*: seq[AdaptedFlowStep]
    functionKey*: string
    executionIndex*: int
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

proc adaptFlowWindowToDeepReview*(window: FlowLayoutWindow;
                                  executionIndex = 0): AdaptedDeepReviewFlow =
  ## Convert a live `FlowLayoutWindow` from the active recorded trace into
  ## DeepReview flow/function/loop/coverage structures.
  let fnName =
    if window.functionName.len > 0: window.functionName
    else: "recorded_trace"
  result = AdaptedDeepReviewFlow(
    functions: @[],
    loops: @[],
    steps: @[],
    functionKey: fnName,
    executionIndex: executionIndex,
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
      if afterHit.found and not afterHit.v.value.isNil:
        let afterTxt = textOf(afterHit.v)
        trunc = truncatedOf(afterHit.v)
        if beforeHit.found and not beforeHit.v.value.isNil:
          let beforeTxt = textOf(beforeHit.v)
          if beforeTxt.len > 0 and afterTxt.len > 0 and beforeTxt != afterTxt:
            rendered = beforeTxt & " => " & afterTxt
          else:
            rendered = afterTxt
        else:
          rendered = afterTxt
      elif beforeHit.found and not beforeHit.v.value.isNil:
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

    if not step.afterReturn.value.isNil:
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

  for cov in adapted.coverage:
    if oldToNew.hasKey(cov.line):
      var mappedCov = cov
      mappedCov.line = oldToNew[cov.line]
      result.coverage.add(mappedCov)
