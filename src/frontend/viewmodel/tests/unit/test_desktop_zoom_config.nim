## test_desktop_zoom_config.nim — GoldenLayout's maximised stack and the
## core's `Layout.zoom` say the same thing (Layout-Gestures §6.6, §7.1).
##
## Over the desktop config of the shared default (`layoutNodeToGoldenConfig`),
## for every stack's active pane:
##
##   * `withZoom` marks exactly one stack `maximised`, the one whose active
##     pane is zoomed, and `zoomOfGoldenConfig` reads that zoom back;
##   * zoom off marks no stack, and reads back as off;
##   * a zoom naming a pane that is no stack's active tab marks no stack;
##   * applying the same zoom twice changes nothing more.

import std/[json, options, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import headless_app/desktop_panes

const ExpectedAssertions = 6

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc rootOf(config: JsonNode): JsonNode =
  if config.hasKey("root"): config["root"] else: config

proc stacksOf(config: JsonNode): seq[JsonNode] =
  ## Every stack item of the config, in document order.
  var found: seq[JsonNode] = @[]
  proc walk(item: JsonNode) =
    if item.isNil or item.kind != JObject: return
    if item{"type"}.getStr == "stack": found.add item
    for c in item{"content"}.getElems: walk(c)
  walk(rootOf(config))
  found

proc maximisedCount(config: JsonNode): int =
  for st in stacksOf(config):
    if st{"maximised"}.getBool(false): inc result

proc activePanes(config: JsonNode): seq[PaneId] =
  ## The active pane of every stack, read the way the translation reads it:
  ## mark each stack in turn and read the zoom back.
  for st in stacksOf(config):
    st["maximised"] = %true
    let z = zoomOfGoldenConfig(config)
    if z.mode != zmOff and z.pane notin result: result.add z.pane
    st.delete("maximised")

let Config = layoutNodeToGoldenConfig(sharedDefaultLayout().tree)

suite "Layout-Gestures §6.6: the desktop's maximised stack is the zoom":

  test "each stack's active pane: one stack marked, and the zoom read back":
    let panes = activePanes(Config.copy())
    var exact, readBack, idempotent = true
    for p in panes:
      let z = LayoutZoom(mode: zmRegion, pane: p)
      let marked = withZoom(Config, z)
      inc lawChecks
      if maximisedCount(marked) != 1: exact = false
      if zoomOfGoldenConfig(marked) != z: readBack = false
      if $withZoom(marked, z) != $marked: idempotent = false
    ck panes.len >= 3
    ck exact
    ck readBack
    ck idempotent

  test "off marks nothing; a pane that is no stack's active tab marks nothing":
    let anyZoom = withZoom(Config, LayoutZoom(mode: zmRegion,
                                              pane: activePanes(Config.copy())[0]))
    let off = withZoom(anyZoom, LayoutZoom(mode: zmOff))
    ck maximisedCount(off) == 0 and zoomOfGoldenConfig(off).mode == zmOff
    ck maximisedCount(withZoom(Config, LayoutZoom(mode: zmRegion,
                                                  pane: paneId("nowhere")))) == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
