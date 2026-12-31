## views/isonim_flow_value_view.nim — the Omniscience value chip and the
## parallel-column band, as views (Shared-DOM-Front-Ends D7.4 (b)).
##
## "Keep the standard CodeTracer Omniscience appearance, produced by the same
## code path as normal debugging." — `DeepReview-GUI.md` §4.4. The chip and the
## band were built by hand in `ui/flow_value_dom.nim` for the debugger's inline
## flow and the review's diff tab; they are now one set of procs generic over
## the renderer (`[R, N]`, the shape every `isonim_*_view.nim` has), rendered
## under `WebRenderer` in the editor and under `MockRenderer` in the headless
## tests. `ui/flow_value_dom` keeps its procs as the web host's thin wrappers,
## so its callers are unchanged.
##
## The shapes, exactly as the debugger draws them:
##
##   span.ct-omni-value                       (renderFlowValueContainer)
##     span.ct-omni-name : "x"                (renderFlowValueName)
##     span.flow-<mode>-value-box#id[iteration] : "10"   (renderFlowValueBox)
##
## The procs build one element each; a host composes them (the chips are
## appended by whoever knows which values exist), as the hand-built versions
## were composed. The parallel-column band is no longer built here: the
## review's diff tab draws its values through
## `ui/review_omniscience_overlay.placeReviewOmniscience`.

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

export signals, computation, components

const
  FlowValueContainerClass* = "ct-omni-value"
    ## The flex container a chip's name and value live in; it carries the
    ## appearance (`styles/components/flow.styl` has no rule for the value box
    ## alone).
  FlowValueNameClass* = "ct-omni-name"

type
  FlowStyle* = seq[(string, string)]
    ## Inline style properties, by the DOM's property name (`width`, `left`,
    ## `fontSize`, …), applied in order.

proc applyFlowStyle[R, N](r: R; node: N; style: FlowStyle) =
  for (name, value) in style:
    r.setStyle(node, name, value)

proc renderFlowValueContainer*[R, N](r: R; style: FlowStyle = @[]): N =
  ## `span.ct-omni-value` — one variable's name and value together.
  result = ui(r):
    span(class = FlowValueContainerClass)
  applyFlowStyle[R, N](r, result, style)

proc renderFlowValueName*[R, N](r: R; name: string): N =
  ## `span.ct-omni-name` — the name half of a chip.
  ui(r):
    span(class = FlowValueNameClass):
      text name

proc renderFlowValueBox*[R, N](r: R; id, className, valueText: string;
                              iteration: int; style: FlowStyle = @[];
                              maxWidth = ""; tooltip = ""): N =
  ## The value half of a chip: `span.<className>#<id>[iteration]`.
  ##
  ## `maxWidth` is applied only when non-empty — how the debugger caps a value
  ## long enough to need "view more" without capping every other one. The
  ## `iteration` attribute is part of the DOM contract (`ui/flow.nim`'s readers
  ## select spans by it).
  result = ui(r):
    span(id = id, class = className, iteration = $iteration):
      text valueText
  applyFlowStyle[R, N](r, result, style)
  if maxWidth.len > 0:
    r.setStyle(result, "maxWidth", maxWidth)
  if tooltip.len > 0:
    r.setAttribute(result, "title", tooltip)
