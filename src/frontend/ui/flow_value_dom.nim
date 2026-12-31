## The Omniscience value surface's own DOM, extracted so more than one host can
## draw it.
##
##   "Keep the standard CodeTracer Omniscience appearance, produced by the same
##    code path as normal debugging."
##   — `codetracer-specs/DeepReview/DeepReview-GUI.md` §4.4
##
## Why this module exists
## ----------------------
## Until UD-3 there were two producers of "an Omniscience value chip": the
## debugger's `ui/flow.flowSimpleValue`, which builds real elements, and the
## review's `ui/unified_diff.monacoValueDecorations`, which asked Monaco to
## inject text carrying the debugger's *class names*. The second is a look-alike
## by construction — it can copy a class but not a box model, not a nesting, and
## not a column — and §4.4 forbids exactly that ("produced by the same code
## path", "Do not create a separate DeepReview-specific inline style").
##
## So the elements moved to one implementation (now `isonim_flow_value_view`)
## and both hosts build them from it.
## `ui/flow.nim` keeps every behaviour it had — the jump, the context menu, the
## tooltip, the scratchpad, the origin badge — by passing them in as hooks; the
## review passes the subset it can honour. What neither can do any more is
## disagree about what a value chip *is*.
##
## The shape, exactly as the debugger draws it
## -------------------------------------------
## A chip::
##
##   <span class="ct-omni-value">
##     <span class="ct-omni-name">x</span>
##     <span class="flow-parallel-value-box flow-parallel-value-before-only">10</span>
##   </span>
##
## The elements are now views generic over the renderer
## (`viewmodel/views/isonim_flow_value_view`, Shared-DOM-Front-Ends D7.4 (b)),
## which `ui/flow.nim` renders under `WebRenderer` itself. What is left here is
## `flowStyleOf`, a `VStyle` as the views' style list, and the chip's two class
## names, re-exported. Everything that *decides* anything —
## which passes are drawn, which of them is selected, how many fit — is pure and
## lives in `viewmodel/viewmodels/review_flow_overlay.nim` for the review and in
## `FlowComponent`'s layout arithmetic for the debugger, so both are testable
## without a browser.

import ui_imports
import ../lib/isonim_styles
import ../viewmodel/views/isonim_flow_value_view

export FlowValueContainerClass, FlowValueNameClass

proc flowStyleOf*(s: VStyle): FlowStyle =
  ## A `VStyle`'s properties as the view's style list.
  if s.isNil:
    return @[]
  for (name, value) in s.attrs:
    result.add(($name, $value))
