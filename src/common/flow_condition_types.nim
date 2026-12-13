## Shared per-condition inline Flow highlight vocabulary.
##
## Kept as a zero-dependency leaf in `src/common/` so `editor_rows.nim`,
## `row_projection.nim`, `flow_condition_highlight.nim`, `editor_surface.nim`,
## Desktop GUI, LiveDiff, and CodeTracer TUI all share ONE type and class codec
## without introducing cross-layer or target-specific dependencies.

const
  FlowConditionTrueClass* = "flow-cond-true"
  FlowConditionFalseClass* = "flow-cond-false"
  FlowConditionSkippedClass* = "flow-cond-skipped"

type
  ConditionHighlightKind* = enum
    chkTrue     ## Evaluated to true (subtle inline green)
    chkFalse    ## Evaluated to false (subtle inline red)
    chkSkipped  ## Short-circuited / not evaluated (subtle dim)

  ConditionHighlightSpan* = object
    startCol*: int  ## 1-based inclusive start column (byte/Monaco column)
    endCol*: int    ## 1-based exclusive end column (byte/Monaco column)
    kind*: ConditionHighlightKind

func conditionHighlightClass*(kind: ConditionHighlightKind): string =
  case kind
  of chkTrue: FlowConditionTrueClass
  of chkFalse: FlowConditionFalseClass
  of chkSkipped: FlowConditionSkippedClass

func isConditionHighlightClass*(cls: string): bool =
  cls == FlowConditionTrueClass or
    cls == FlowConditionFalseClass or
    cls == FlowConditionSkippedClass

func conditionKindOfClass*(cls: string): ConditionHighlightKind =
  if cls == FlowConditionTrueClass: chkTrue
  elif cls == FlowConditionFalseClass: chkFalse
  elif cls == FlowConditionSkippedClass: chkSkipped
  else:
    raise newException(ValueError,
      "conditionKindOfClass: '" & cls & "' is not a flow condition highlight class")
