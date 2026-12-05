## viewmodels/flow_value_text.nim — a recorded flow value as the flow draws
## it: PLAT-2's text at the flow budget, on one line.
##
## Kept apart from `flow_vm` so that `flow_layout`, which `flow_vm` imports,
## can present a value when a reader first asks for its text
## (`flow_layout.textOf`; Omniscience-Flow.md "A flow value is presented
## when its line can be seen").
##
## Works on both the C and JS backends.

import std/[json, strutils]

import ../../../common/value_presentation
import ../../../common/value_presentation/json_adapter

var flowValuePresentations*: int
  ## How many recorded values have been rendered to text: a work counter,
  ## read by `test_flow_value_presentations.nim`. Decoding a window presents
  ## none; a value is presented when its text is first read, or when the band
  ## of lines it is on is presented (`flow_layout.presentLines`).

func sanitizeInlineFlowText*(s: string): string =
  ## Collapse embedded newlines for single-line inline Flow chips while
  ## trimming surrounding line breaks.
  result = s.strip(chars = {'\r', '\n'})
  result = result.replace("\r\n", " ").replace("\n", " ").replace("\r", " ")

proc presentFlowValue*(value: JsonNode):
    tuple[text: string; truncated: bool; tooltip: string] =
  ## One recorded value at the flow surface's budget: PLAT-2's pipeline, so it
  ## reads as every other surface reads it.
  inc flowValuePresentations
  let pv = json_adapter.toPValue(value)
  let presented = present(pv, FlowBudget)
  (sanitizeInlineFlowText(presented.root.text), presented.truncated, valueTooltip(pv))
