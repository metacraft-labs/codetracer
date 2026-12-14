## test_zgui_editor_keys.nim — the hooks the zgui window's key path offers
## the features layered over the editor (`app/zgui_editor_keys`).
##
## The cases hold:
##
##   * with no hooks set the key path routes as before: the scope path and
##     the navigation mode reach the router unchanged, and nothing consumes;
##   * a feature's `beforeRoute` pushes a layer on the real router, extends the
##     path and chooses the mode, and the router then resolves the key in that
##     layer;
##   * `onResolved` sees the router's answer and can consume it;
##   * the host's side answers as if there were no editor until the window
##     lends one, and `requestEditorTick` reaches `onFrame` through it.
##
## The router is the shipped `KeymapRouter` over the CUA base.

import std/unittest
import ../../../common/assertion_tally

import ../app/zgui_editor_keys
import ../../viewmodel/keymap/[context_keys, operation_catalogue]
from ../../../common/key_names import kpNative

const Delivery = KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                             keyProtocol: kpNative)
  ## As the zgui window delivers keys (`main.ZguiDelivery`).

var countedAssertions = 0
const ExpectedAssertions = 13

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc editorPath(): ScopePath =
  @[element(ekWindow, "window"), pane("editor"), element(ekEditor, "editor", "editor")]

suite "the zgui window's editor key hooks":

  test "no hooks: the path and mode are untouched and nothing consumes":
    gEditorKeyHooks = ZguiEditorKeyHooks()
    var router = initKeymapRouter(bkCua, Delivery)
    var path = editorPath()
    var mode = nmNormal
    var facts = SessionFacts()
    hookBeforeRoute(router, path, mode, facts)
    ck path.len == 3
    ck mode == nmNormal and not facts.findWidgetVisible
    let res = router.route(facts, path, mode, "Right", 0)
    ck not hookResolved(res, 0)

  test "a feature's layer, scope and mode reach the router; its answer can be consumed":
    var pushed = false
    var seen: EditingResolution
    gEditorKeyHooks = ZguiEditorKeyHooks(
      beforeRoute: proc(router: var KeymapRouter; path: var ScopePath;
                        navMode: var NavigationMode; facts: var SessionFacts) =
        if not pushed:
          discard router.pushLayer(FindTable, "find", "FIND")
          pushed = true
        path.add element(ekOverlay, "find")
        navMode = nmSearch
        facts.findWidgetVisible = true,
      onResolved: proc(res: EditingResolution; nowMs: int64): bool =
        seen = res
        res.kind == erOperation and res.operation.len > 0 and nowMs == 7)
    var router = initKeymapRouter(bkCua, Delivery)
    var path = editorPath()
    var mode = nmNormal
    var facts = SessionFacts()
    hookBeforeRoute(router, path, mode, facts)
    ck pushed
    ck path.len == 4 and path[^1].kind == ekOverlay
    ck mode == nmSearch and facts.findWidgetVisible
    let res = router.route(facts, path, mode, "Escape", 7)
    ck hookResolved(res, 7) == (res.kind == erOperation and res.operation.len > 0)
    ck seen.kind == res.kind and seen.operation == res.operation

  test "the host answers as if there were no editor until the window lends one":
    gEditorHost = ZguiEditorHost()
    ck editorFrame().isNil
    ck not editorHasFocus()
    requestEditorRedraw()
    var ticks = 0
    gEditorKeyHooks = ZguiEditorKeyHooks(onFrame: proc(nowMs: int64) = inc ticks)
    requestEditorTick()
    ck ticks == 0
    gEditorHost = ZguiEditorHost(hasFocus: proc(): bool = true,
                                 tick: proc() = hookFrame(1))
    ck editorHasFocus()
    requestEditorTick()
    ck ticks == 1

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
