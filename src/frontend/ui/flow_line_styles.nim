## Pure per-line CSS classes for the Omniscience flow overlay.
##
## THE RULE ITSELF LIVES IN `common/flow_line_rule.nim` since 2026-09-23 —
## `flowStyledLines`, `hasBranchStateAt`, `insideUntakenBranch` and the
## `FlowLineStyleKind` they answer in — and is re-exported here, so every
## existing importer of this module keeps its names. What stays here is the
## part that IS rendering: the CSS class each kind is painted with. The split
## is what lets the ViewModel layer call the same rule without the Embed SDK
## facade reaching the desktop UI tree (`ci/test/sdk-facade-boundary.sh`).

import ../../common/flow_line_rule
export flow_line_rule

const
  FlowLineHitClass* = "line-flow-hit"
  FlowLineSkipClass* = "line-flow-skip"
  FlowLineUnknownClass* = "line-flow-unknown"

func flowLineStyleClass*(kind: FlowLineStyleKind): string =
  ## The CSS class `styles/components/flow.styl` styles this kind with.
  case kind
  of flskHit: FlowLineHitClass
  of flskSkip: FlowLineSkipClass
  of flskUnknown: FlowLineUnknownClass

func skippedActiveLoopBodyLines*(
    activeLoops: openArray[tuple[loopIndex, iteration, registeredLine: int]],
    steps: openArray[tuple[loopIndex, iteration, line: int]]): seq[int] =
  ## Loop-body lines (excluding each loop's registered header line) that
  ## executed in at least one pass of an active loop, minus those executed in
  ## the loop's currently selected iteration. Lines in this set should dim
  ## with `FlowLineSkipClass` instead of staying lit from earlier iterations.
  var allBodyLines: seq[int] = @[]
  var hitBodyLines: seq[int] = @[]
  for active in activeLoops:
    for st in steps:
      if st.loopIndex == active.loopIndex and st.line != active.registeredLine:
        if st.line notin allBodyLines:
          allBodyLines.add(st.line)
        if st.iteration == active.iteration and st.line notin hitBodyLines:
          hitBodyLines.add(st.line)
  for line in allBodyLines:
    if line notin hitBodyLines:
      result.add(line)

func flowLineStyleClassForIteration*(kind: FlowLineStyleKind; line: int;
                                     skippedLoopBodyLines: openArray[int]): string =
  ## Per-line CSS class, dimming loop-body lines skipped on the active pass.
  if line in skippedLoopBodyLines:
    FlowLineSkipClass
  else:
    flowLineStyleClass(kind)
