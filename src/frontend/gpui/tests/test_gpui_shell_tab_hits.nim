## test_gpui_shell_tab_hits.nim — CTFEAT-M1: on GPUI's Shell header, a press
## lands on the terminal tab element DRAWN under it.
##
## The header's tabs are drawn left to right as elements of fixed widths (a
## label, its `×`, the gap before the next tab); the hit test reads
## `shellTabRects`. The two must agree for every tab: a gap the rectangles
## kept and the drawing did not would draw the second tab one column left of
## where it is hit, so pressing its drawn `×` would show the tab instead of
## closing it.
##
## Read from the render plan (the shim's own shadow tree): each header child's
## drawn x is the sum of the drawn widths before it. For the 2nd and 3rd tabs
## (where a lost gap shows), a press at the centre of the drawn `×` must hit
## that tab's close control, and at the centre of the drawn label that tab.

import std/[json, strutils, unittest]
import isonim_gpui/[renderer, bindings]
import ../../../common/assertion_tally

import codetracer_embed
import ../shell_leaf
import ../window_geometry

const ExpectedAssertions = 16

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc findAttr(n: JsonNode; attr: string): JsonNode =
  if n{"attributes"}{attr}.getStr.len > 0: return n
  for c in n{"children"}.getElems:
    let f = findAttr(c, attr)
    if not f.isNil: return f
  nil

proc widthPx(n: JsonNode): int =
  let w = n{"styles"}{"w"}.getStr
  if w.endsWith("px"): parseInt(w[0 ..< w.len - 2]) else: -1

suite "CTFEAT-M1: GPUI's terminal tabs are hit where they are drawn":
  test "the drawn `×` of the 2nd and 3rd tab closes that tab":
    gpui_reset_tree()
    var r: GpuiRenderer
    let pane = r.createElement("div")
    let groups = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux))
    let t0 = groups.createTerminal(profileId = "bash")
    let t1 = groups.createTerminal(profileId = "zsh")
    let t2 = groups.createTerminal(profileId = "fish")
    let body = PxRect(x: 0, y: 0, w: 1400, h: 400)
    ck drawShell(r, pane, t2.shellVM, body, groups)
    let rects = shellTabRects(body, groups)
    ck rects.len == 3
    let plan = parseJson(renderPlanJson(r, pane))
    let header = findAttr(plan, "data-ct-shell-header")
    ck not header.isNil
    # The drawn x of each tab's label and `×`, from the drawn widths.
    var drawnLabel, drawnClose: seq[int]
    var x = rects[0].label.x
    for child in header{"children"}.getElems:
      let w = child.widthPx
      if child{"attributes"}{"data-ct-terminal-tab"}.getStr.len > 0:
        drawnLabel.add x
      elif child{"attributes"}{"data-ct-terminal-tab-close"}.getStr.len > 0:
        drawnClose.add x
      if w < 0: break   # the status words: past the tabs
      x += w
    ck drawnLabel.len == 3 and drawnClose.len == 3
    let ids = [t0.tabId, t1.tabId, t2.tabId]
    for i in 1 .. 2:
      checkpoint("tab " & $i & ": drawn label at " & $drawnLabel[i] &
                 ", hit rect at " & $rects[i].label.x & "; drawn × at " &
                 $drawnClose[i] & ", hit rect at " & $rects[i].close.x)
      ck drawnLabel[i] == rects[i].label.x
      ck drawnClose[i] == rects[i].close.x
      let y = rects[i].close.y + rects[i].close.h div 2
      let onClose = t2.shellVM.shellHitAt(body, drawnClose[i] + rects[i].close.w div 2,
                                          y, groups)
      ck onClose.kind == gshTabClose
      ck onClose.tabId == ids[i]
      let onLabel = t2.shellVM.shellHitAt(body, drawnLabel[i] + 2, y, groups)
      ck onLabel.kind == gshTab
      ck onLabel.tabId == ids[i]

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: ", countedAssertions
    check countedAssertions == ExpectedAssertions
