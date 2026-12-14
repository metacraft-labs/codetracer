## test_zgui_table_overflow_press.nim — a press on a cut table cell's `…` in
## the zgui window is routed (Horizontal-Overflow.md §5.3; Input-Routing §5.1):
## the view's hit test names the `…` and the operation it carries
## (`list.show-detail`, as `views/table_overflow_dom` does in the browser), and
## the window's pointer keymap decides what the press runs.
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_table_overflow_press.nim
##
## No mocks: the Calltrace story mounted by the shipped story host, the shipped
## view, zgui's own headless document and pointer dispatch, and the window's
## press routing as `zgui/main` installs it — the shipped router over the CUA
## base keymap, and a user's row parsed by the shipped parser.

import std/[strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import ../../stories/[story_frames, story_mount]
import ../zgui_view_support
import ../../viewmodel/input/element_press
import ../../viewmodel/keymap/[context_keys, editing_keymap, keymap_router,
                               scope_path, user_keymap]
import ../../viewmodel/viewmodels/product_mode
from ../../../common/key_names import KeyModifiers, kpNative

var countedAssertions = 0
const ExpectedAssertions = 8

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Window = KeyDelivery(frontEnd: feGpui, platform: pkLinux,
                           keyProtocol: kpNative)

proc routeWith(router: KeymapRouter) =
  ## The window's press routing as `zgui/main` installs it: the pointer rows
  ## of `router`, else the operation the pressed element carries.
  nativePressRoute = proc(paneId, kind, carried: string;
                          modifiers: uint32): string =
    let path = @[element(ekWindow, "window"), pane(paneId)]
    resolveElementPress(routerResolver(router,
                          SessionFacts(product: pmDebug, replayLoaded: true)),
                        path, kind, carried, KeyModifiers({}), "Click").operation

proc allWithClass(node: ZguiNode; class: string; found: var seq[ZguiNode]) =
  let r = ZguiRenderer()
  if class in node.getAttribute("class").split(' '):
    found.add node
  var c = r.firstChild(node)
  while not c.isNil:
    allWithClass(c, class, found)
    c = r.nextSibling(c)

proc firstWithClass(node: ZguiNode; class: string): ZguiNode =
  var found: seq[ZguiNode]
  allWithClass(node, class, found)
  if found.len > 0: found[0] else: noNode

suite "a press on a cut call box's `…` in the zgui window":
  test "is the router's: nothing unrouted, a user's row, then the carried operation":
    var host: ZguiNode
    var dispose: StoryDispose
    openHeadless(420, 1000, storySurfaceCss, zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      let surfaceEl = createSurface(r, root, "panel", "calltrace")
      host = createAppShell(r, surfaceEl, "panel", "calltrace", "Calltrace")
      dispose = mountPanelStory(r, host, "calltrace", "populated"))
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      var boxes: seq[ZguiNode]
      allWithClass(host, "call-child-box", boxes)
      var box = noNode
      for b in boxes:
        if b.getAttribute("data-ct-cut") == "call":
          box = b
          break
      ck not box.isNil
      let b = borderBox(box)
      let key = box.getAttribute("data-ct-cell").split('|')[1]
      proc pressEllipsis() =
        discard zg_headless_pointer(3, b.x + b.w - 2, b.y + b.h / 2)
        discard settle()

      # CONTROL: the view holds no press handler of its own; with no press
      # routing installed the `…` opens nothing.
      nativePressRoute = nil
      pressEllipsis()
      ck firstWithClass(host, "ct-table-detail").isNil

      # A user's row takes the press over: it runs that operation instead.
      var ranInstead: seq[string]
      nativePressFallback = proc(operation: string) = ranInstead.add operation
      routeWith(initKeymapRouter(bkCua, Window, user = parseUserKeymap("""[
        { "key": "click", "command": "debugger.step-over",
          "when": "paneKind == calltrace && elementKind == value" }]""")))
      pressEllipsis()
      ck firstWithClass(host, "ct-table-detail").isNil
      ck ranInstead == @["debugger.step-over"]

      # The window's router over the CUA base: the press runs what the `…`
      # carries — the row's full text opens under it, and closes again.
      routeWith(initKeymapRouter(bkCua, Window))
      pressEllipsis()
      let detail = firstWithClass(host, "ct-table-detail")
      ck not detail.isNil and detail.getAttribute("data-ct-detail") == key
      ck ranInstead.len == 1
      pressEllipsis()
      ck firstWithClass(host, "ct-table-detail").isNil
      ck true
    finally:
      nativePressRoute = nil
      nativePressFallback = nil
      dispose()
      closeHeadless()

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
