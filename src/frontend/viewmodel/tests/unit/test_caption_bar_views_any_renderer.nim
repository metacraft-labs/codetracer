## test_caption_bar_views_any_renderer.nim
##
## The debugger window's caption bar is filled by views that used to have a
## browser-only entry point: the debug shell's chrome (`renderDebugChromeInto`),
## the session tabs (`renderSessionTabsInto`), the command palette's mount
## (`mountIsoNimCommandPalettePanel`) and the toolbar's marks
## (`attachControlMarks`). Each now has an overload generic over the renderer,
## so a native renderer (the zgui story host) draws the bar the browser draws.
## This suite holds those overloads to what the browser's do, under
## `MockRenderer`:
##
##   * a host is emptied, given the view's class and filled with the view's
##     children (the view's own root is not kept);
##   * every mark lands on its button, first, before the tooltip, and only
##     when asked: a renderer that does not say it draws inline SVG
##     (`drawsInlineSvg`, which `MockRenderer` does not answer) gets a
##     toolbar without marks, as before;
##   * a mark's element form (`renderControlMark`) is hidden from assistive
##     technology, as the browser's `buildMark` is, and it and the string
##     form GPUI draws from (`svgMarkup`) fill a solid shape in
##     `currentColor` and give a miter-joined stroke, and only that, the
##     asset files' `stroke-miterlimit="10"`; `markFor` answers an empty
##     mark, not the table's first, for a control the bar does not have.
##
## The backend is `MockBackendService`, the stand-in the ViewModel testing
## architecture names: the palette and the toolbar need a store, and nothing
## asserted here is a request to it.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/testing/mock_dom
import isonim/viewmodel

import backend/[backend_service, mock_backend]
import store/replay_data_store
import viewmodels/[command_palette_vm, debug_controls_vm]
import views/[debug_control_marks, isonim_command_palette_view,
  isonim_debug_controls_view, isonim_debug_shell_view, isonim_session_tabs_view]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 40

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc classOf(n: MockNode): string = n.attributes.getOrDefault("class", "")

proc elements(n: MockNode): seq[MockNode] =
  for c in n.children:
    if c.kind == mnkElement: result.add c

proc newStore(): ReplayDataStore =
  createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())

proc hostWithStaleChild(r: MockRenderer; id: string): MockNode =
  ## A host as the menu shell leaves it, plus what a previous render left.
  result = r.createElement("div")
  r.setAttribute(result, "id", id)
  r.appendChild(result, r.createElement("span"))

suite "the caption bar's views under any renderer":

  test "findDescendantById walks below the root, depth first":
    let r = MockRenderer()
    let root = r.createElement("div")
    r.setAttribute(root, "id", "target")
    let a = r.createElement("div")
    r.appendChild(root, r.createTextNode("text first"))
    r.appendChild(root, a)
    let deep = r.createElement("button")
    r.setAttribute(deep, "id", "target")
    r.appendChild(a, deep)
    ck findDescendantById(r, root, "target") == deep
    ck findDescendantById(r, root, "absent").isNil

  test "the debug shell's host is emptied and given the shell, closed":
    let r = MockRenderer()
    let host = hostWithStaleChild(r, DebugShellId)
    renderDebugChromeInto[MockRenderer, MockNode](r, host, 3)
    ck host.classOf == DebugShellClass
    ck host.attributes["id"] == DebugShellId
    let kids = host.elements
    ck kids.len == 1
    ck kids[0].attributes["id"] == commandPaletteHostId(3)
    ck kids[0].classOf == DebugCommandPaletteHostClass

  test "one session: one tab, no close, the single-session bar":
    let r = MockRenderer()
    let host = hostWithStaleChild(r, SessionTabBarId)
    renderSessionTabsInto[MockRenderer, MockNode](r, host,
      @[SessionTabRecord(label: "noir-space-ship")], 0)
    ck host.classOf == SessionTabBarSingleClass
    var tabs: seq[MockNode]
    for c in host.elements:
      if SessionTabClass in c.classOf.splitWhitespace: tabs.add c
    ck tabs.len == 1
    ck tabs[0].classOf == SessionTabActiveClass
    ck tabs[0].elements.len == 1          # the label only: no close
    ck tabs[0].elements[0].children[0].text == "noir-space-ship"
    ck host.elements[0] == tabs[0]        # the stale child is gone

  test "two sessions: the plain bar, each tab with its close":
    let r = MockRenderer()
    let host = hostWithStaleChild(r, SessionTabBarId)
    renderSessionTabsInto[MockRenderer, MockNode](r, host,
      @[SessionTabRecord(label: "a"), SessionTabRecord(label: "b")], 1)
    ck host.classOf == SessionTabBarClass
    ck host.elements[0].elements.len == 2
    ck host.elements[1].classOf == SessionTabActiveClass

  test "the palette is mounted into its host, closed":
    let r = MockRenderer()
    let host = r.createElement("div")
    let vm = createCommandPaletteVM(newStore())
    mountIsoNimCommandPalettePanel[MockRenderer, MockNode](r, host, vm)
    ck host.elements.len == 1
    let cls = host.elements[0].classOf.splitWhitespace
    ck "command-container" in cls
    ck CommandPaletteHiddenModifier in cls
    vm.dispose()

  test "a renderer that does not draw inline SVG gets no marks":
    let r = MockRenderer()
    let vm = createDebugControlsVM(newStore())
    let panel = renderDebugControlsPanel[MockRenderer, MockNode](r, vm)
    var marks = 0
    proc count(n: MockNode) =
      if n.attributes.hasKey("data-mark"): inc marks
      for c in n.children: count(c)
    count(panel)
    ck marks == 0
    vm.dispose()

  test "attachControlMarksTo puts each mark first on its own button":
    let r = MockRenderer()
    let vm = createDebugControlsVM(newStore())
    let panel = renderDebugControlsPanel[MockRenderer, MockNode](r, vm)
    ck attachControlMarksTo[MockRenderer, MockNode](r, panel) == ControlMarkCount
    var onItsButton = 0
    var beforeTooltip = 0
    for m in ControlMarks:
      let button = findDescendantById(r, panel, m.buttonId)
      let kids = button.elements
      if kids.len > 0 and kids[0].tag == "svg" and
          kids[0].attributes.getOrDefault("data-mark") == m.action and
          kids[0].attributes.getOrDefault("viewBox") == m.viewBox:
        inc onItsButton
      if kids.len > 1 and kids[1].classOf == "custom-tooltip":
        inc beforeTooltip
    ck onItsButton == ControlMarkCount
    ck beforeTooltip == ControlMarkCount
    vm.dispose()

  test "attachControlMarksTo places nothing where there are no buttons":
    let r = MockRenderer()
    let empty = r.createElement("div")
    ck attachControlMarksTo[MockRenderer, MockNode](r, empty) == 0
    ck empty.children.len == 0

  test "markFor answers an empty mark for a control the bar does not have":
    # GPUI and the terminal's graphics icons ask for a control's mark by its
    # action. One the bar lacks gets no button to attach to and nothing to
    # draw; the table's first mark would put history-back's arrow on it.
    let missing = markFor("no-such-control")
    ck missing.buttonId.len == 0
    ck missing.shapes.len == 0
    ck markFor("no-such-control",
               ExperimentalTransportControlMarks).buttonId.len == 0
    # CONTROL: a control the bar has is found, so the misses above are not
    # simply what every lookup answers.
    ck markFor("continue").buttonId == "continue-image"

  test "svgMarkup fills the dot in currentColor and miter-limits the chevron":
    # The string form GPUI writes each mark's file from, `currentColor` then
    # replaced by the control's ink. `continue` is a filled dot (its first
    # shape) under a chevron stroked as the production assets were: butt
    # ends, miter joins and `stroke-miterlimit="10"` where SVG's default is 4
    # (https://www.w3.org/TR/SVG2/painting.html#StrokeMiterlimitProperty).
    let m = markFor("continue")
    let svg = svgMarkup(m)
    # `fill="none"` here would draw the chevron with no dot.
    ck ("<path d=\"" & m.shapes[0].d & "\" fill=\"currentColor\"/>") in svg
    ck "stroke-linejoin=\"miter\" stroke-miterlimit=\"10\"/>" in svg
    ck svg.count("stroke-miterlimit") == 1       # the chevron's, not the dot's
    # CONTROL: a round join has no miter to limit.
    ck "stroke-miterlimit" notin svgMarkup(markFor("history-back"))

  test "renderControlMark hides the mark and miter-limits a miter join":
    # The element form, set as the browser's `buildMark` sets it. The button
    # names itself in its title, so the mark is `aria-hidden`: announced as
    # well, it would name the control twice
    # (https://www.w3.org/TR/wai-aria-1.2/#aria-hidden).
    let r = MockRenderer()
    let svg = renderControlMark[MockRenderer, MockNode](r, markFor("continue"))
    ck svg.attributes.getOrDefault("aria-hidden") == "true"
    let paths = svg.elements
    ck paths.len == 2
    if paths.len == 2:
      # The dot: solid in the button's colour, with no stroke to limit.
      ck paths[0].attributes.getOrDefault("fill") == "currentColor"
      ck "stroke-miterlimit" notin paths[0].attributes
      # The chevron: a miter join, so it carries the assets' limit.
      ck paths[1].attributes.getOrDefault("stroke-linejoin") == "miter"
      ck paths[1].attributes.getOrDefault("stroke-miterlimit") == "10"
    # CONTROL: a round join has no miter to limit.
    let back = renderControlMark[MockRenderer, MockNode](r,
                                                         markFor("history-back"))
    ck back.elements.len == 1 and
       "stroke-miterlimit" notin back.elements[0].attributes

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
