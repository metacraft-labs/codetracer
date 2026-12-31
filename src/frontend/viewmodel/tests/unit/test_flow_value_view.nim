## test_flow_value_view.nim
##
## The Omniscience value chip is a view generic over the renderer
## (Shared-DOM-Front-Ends D7.4 (b)). This suite renders the very procs the
## debugger's inline flow renders, under `MockRenderer`, and checks the markup
## the Playwright page objects read (`FlowValue`): the classes, the value box's
## id scheme and `iteration` attribute, and the inline styles.
##
## No mock beyond `MockRenderer`: the views take plain values.

import std/[strutils, tables, unittest]

import isonim/testing/mock_dom

import views/isonim_flow_value_view

proc renderFlowValueChip[R, N](r: R; name, boxId, boxClass, valueText: string;
                               iteration: int; style: FlowStyle = @[];
                               boxStyle: FlowStyle = @[]; maxWidth = ""): N =
  ## A whole chip: the container with its name and its value box.
  result = renderFlowValueContainer[R, N](r, style)
  r.appendChild(result, renderFlowValueName[R, N](r, name))
  r.appendChild(result, renderFlowValueBox[R, N](r, boxId, boxClass, valueText,
                                                 iteration, boxStyle, maxWidth))

proc classes(node: MockNode): seq[string] =
  node.attributes.getOrDefault("class", "").splitWhitespace()

proc textOf(node: MockNode): string =
  if node.kind == mnkText:
    return node.text
  for child in node.children:
    result.add textOf(child)

suite "the flow value chip":

  test "the container carries the appearance class and the given style":
    let node = renderFlowValueContainer[MockRenderer, MockNode](
      MockRenderer(), @[("fontSize", "12px"), ("lineHeight", "18px")])
    check node.tag == "span"
    check FlowValueContainerClass in node.classes
    check node.styles["fontSize"] == "12px"
    check node.styles["lineHeight"] == "18px"

  test "the name half carries the name":
    let node = renderFlowValueName[MockRenderer, MockNode](MockRenderer(), "x")
    check node.classes == @[FlowValueNameClass]
    check node.textOf == "x"

  test "the value box carries its id, class, iteration and text":
    let node = renderFlowValueBox[MockRenderer, MockNode](
      MockRenderer(), "flow-1-0-3-12-x", "flow-loop-value-box flow-std-default-box",
      "10", 3)
    check node.attributes["id"] == "flow-1-0-3-12-x"
    check "flow-std-default-box" in node.classes
    check node.attributes["iteration"] == "3"
    check node.textOf == "10"
    check "maxWidth" notin node.styles

  test "a value box is capped only when a max width is given":
    let capped = renderFlowValueBox[MockRenderer, MockNode](
      MockRenderer(), "id", "box", "a long value", 0, maxWidth = "80px")
    check capped.styles["maxWidth"] == "80px"

  test "a whole chip is the container with its name, then its value":
    let chip = renderFlowValueChip[MockRenderer, MockNode](
      MockRenderer(), "i", "flow-1-0-2-5-i", "flow-inline-value-box", "2", 2)
    check FlowValueContainerClass in chip.classes
    check chip.children.len == 2
    check chip.children[0].classes == @[FlowValueNameClass]
    check chip.children[0].textOf == "i"
    check chip.children[1].attributes["iteration"] == "2"
    check chip.children[1].textOf == "2"
