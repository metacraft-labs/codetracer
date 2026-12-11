## test_element_press_references_and_fallback.nim -- what one press on an
## element runs (`viewmodel/input/element_press`), and how an element is
## bound to the operation it carries (`viewmodel/input/element_operations`),
## on the C and JS backends.
##
## A press on an element is the pointer keymap's to decide: the row for the
## gesture with its modifiers, then the row for the plain gesture; else, for
## an element's primary press, the operation the element carries. What is
## pinned, each a behaviour that a mutation of these modules once got past:
##
##   * a modified press with no row of its own is the plain press: Ctrl + Click
##     on a call row goes to the call, as a click does;
##   * an element that carries its operation for another gesture
##     (`DoubleClick:<operation>`, the unified diff's "N hidden lines" label)
##     runs exactly that operation on that gesture, and nothing on a single
##     press;
##   * only an element bound `onDown` is marked as pressed on its press
##     (`data-ct-press="down"`); every other element is pressed on its click.
##
## The router and the base keymap are the shipped ones; where a case is about
## the element's own reference and not about any row, the keymap is one with
## no rows at all. Elements are drawn under IsoNim's `MockRenderer`.

import std/[tables, unittest]

import isonim/testing/mock_dom

import ../../input/element_operations
import ../../keymap/[context_keys, editing_keymap, keymap_router, scope_path]
import ../../viewmodels/product_mode
import ../../../../common/key_names

const
  Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                        keyProtocol: kpNative)
  DiffUnfold = "diff.show-unchanged-region"
    ## What the unified diff's hidden-lines label runs on its double click.
  PressDownMark = "data-ct-press"
    ## The attribute the DOM pointer listener reads to press an element on
    ## its press rather than its click (`PressDownValue` when it does).

let shipped = routerResolver(initKeymapRouter(bkCua, Desktop),
                             SessionFacts(product: pmDebug))
  ## The desktop's router over the shipped CUA base, with no user rows.

proc inPane(paneKind: string): ScopePath =
  @[element(ekWindow, "window"), pane(paneKind)]

proc noRows(path: ScopePath; gesture: string): EditingResolution =
  ## A pointer keymap holding no row at all: every press is the element's own.
  EditingResolution(kind: erNothing)

suite "a modified press with no row of its own is the plain press":
  test "Ctrl + Click on a call row goes to the call, as a plain click does":
    let plain = resolveElementPress(shipped, inPane("calltrace"), "row", "", {},
                                    "Click")
    check plain.operation == "calltrace.go-to-call"
    let ctrl = resolveElementPress(shipped, inPane("calltrace"), "row", "",
                                   {kmodCtrl}, "Click")
    check ctrl.operation == "calltrace.go-to-call"
    check ctrl.byRow

  test "Shift + Click on a point selects it, as a plain click does":
    let shift = resolveElementPress(shipped, inPane("pointList"), "row", "",
                                    {kmodShift}, "Click")
    check shift.operation == "point-list.select"
    check shift.byRow

  test "CONTROL: a modified press with a row of its own runs that row":
    # Ctrl + Click on an inline value pins it to the scratchpad.
    let pin = resolveElementPress(shipped, inPane("editor"), "value", "",
                                  {kmodCtrl}, "Click")
    check pin.operation == "scratchpad.add-value"
    check pin.byRow

suite "a reference an element carries for another gesture":
  test "the reference names its gesture, and splits back into it and the operation":
    check carriedReference("Click", DiffUnfold) == DiffUnfold
    let reference = carriedReference("DoubleClick", DiffUnfold)
    check reference == "DoubleClick:" & DiffUnfold
    let double = splitCarried(reference)
    check double.gesture == "DoubleClick"
    check double.operation == DiffUnfold
    let bare = splitCarried(DiffUnfold)
    check bare.gesture == "Click"
    check bare.operation == DiffUnfold

  test "the element's double click runs the operation, its single press nothing":
    let carried = carriedReference("DoubleClick", DiffUnfold)
    let double = resolveElementPress(noRows, inPane("editor"), ButtonElementKind,
                                     carried, {}, "DoubleClick")
    check double.operation == DiffUnfold
    check not double.byRow
    let single = resolveElementPress(noRows, inPane("editor"), ButtonElementKind,
                                     carried, {}, "Click")
    check single.operation == ""

suite "an element bound to the operation it carries":
  test "a plain binding carries the operation and is pressed on its click":
    let r = MockRenderer()
    let node = r.createElement("button")
    var ran: seq[string]
    r.bindOperation(node, "calltrace.go-to-call",
                    proc(p: PressInfo) = ran.add "go")
    check node.attributes.getOrDefault(OperationAttribute, "") ==
      "calltrace.go-to-call"
    check PressDownMark notin node.attributes
    check runBoundOperation(node, "calltrace.go-to-call", PressInfo())
    check ran == @["go"]

  test "an onDown binding is marked as pressed on its press":
    let r = MockRenderer()
    let node = r.createElement("span")
    let unfold = proc(p: PressInfo) = discard
    r.bindOperation(node, DiffUnfold, unfold, onDown = true)
    check node.attributes.getOrDefault(PressDownMark, "") == PressDownValue
    check node.attributes.getOrDefault(OperationAttribute, "") == DiffUnfold

  test "a binding to an operation the element does not carry draws neither mark":
    let r = MockRenderer()
    let node = r.createElement("span")
    var ran = 0
    let pin = proc(p: PressInfo) = inc ran
    r.bindOperation(node, "scratchpad.add-value", pin, carried = false)
    check OperationAttribute notin node.attributes
    check PressDownMark notin node.attributes
    check runBoundOperation(node, "scratchpad.add-value", PressInfo())
    check ran == 1
