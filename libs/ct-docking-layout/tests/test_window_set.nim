## test_window_set.nim — `WindowSet`'s own operations: the routines that are
## about top-level WINDOWS rather than about one window's layout.
##
## Laws, on sets built from the sample product's panes:
##
##   * `clone` is deep: changing a copy's trees leaves the original set as
##     it was;
##   * `openWindow` adds a window, with its id and bounds, only to a
##     `wcMultiWindow` set, never under an id the set already has
##     (`wpDuplicateWindowId`), and never holding a pane another window
##     places or docks (`wpPaneInTwoWindows`); the set asked is unchanged;
##   * `closeWindow` refuses to close the last window (`wpNoWindows`) and an
##     id the set does not have (`wpUnknownWindow`), and leaves the focus on a
##     window that is still there;
##   * `focus` moves the focus and answers `wsNoOp` for the window already
##     focused, as every outcome tells "nothing changed" from "it changed";
##   * `restoreWindowSet(saveWindowSet(ws))` gives back every window's id,
##     layout and bounds (or their absence), the focus and the capacity.

import std/[json, options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 29

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc key(l: Layout): string = $saveLayout(l)

proc editorAndState(): Layout =
  initLayout(row([pane(paneEditor, "Editor", weight = 1.0),
                  pane(paneState, "Variables", weight = 1.0)]))

proc shellOnly(): Layout = initLayout(pane(paneShell, "Shell"))

proc refusedAs(o: WindowSetOutcome; kind: WindowSetProblemKind): bool =
  o.kind == wsRefused and o.problem.kind == kind

proc sameBounds(a, b: Option[WindowBounds]): bool =
  if a.isNone or b.isNone:
    return a.isNone and b.isNone
  let (p, q) = (a.get, b.get)
  p.x == q.x and p.y == q.y and p.width == q.width and p.height == q.height

suite "WindowSet.clone: a deep copy":

  test "changing a clone's trees leaves the original set as it was":
    let ws = multiWindow([editorAndState(), shellOnly()])
    let before = @[key(ws.windows[0].layout), key(ws.windows[1].layout)]
    var copy = ws.clone()
    copy.windows[0].layout.tree.children[0].title = "Renamed"
    copy.windows[0].layout.tree.children[1].weight = 5.0
    copy.windows[1].layout.tree.title = "Elsewhere"
    ck key(copy.windows[0].layout) != before[0]
    ck key(ws.windows[0].layout) == before[0]
    ck key(ws.windows[1].layout) == before[1]

suite "WindowSet.openWindow: a window is added, never a pane twice":

  test "a window of fresh panes is added under its id, with its bounds":
    let ws = multiWindow([editorAndState()])
    let bounds = some(WindowBounds(x: 1300, y: 40, width: 640, height: 480))
    let o = ws.openWindow(WindowId(4), shellOnly(), bounds)
    ck o.kind == wsApplied
    if o.kind == wsApplied:
      ck o.windows.windows.len == 2 and o.windows.windows[1].id == WindowId(4)
      ck sameBounds(o.windows.windows[1].bounds, bounds)
      ck o.windows.isValid({paneEditor, paneState, paneShell})
    ck ws.windows.len == 1

  test "a window holding a pane another window places or docks is refused":
    let ws = multiWindow([editorAndState()])
    # Placed in the new window and in the existing one.
    let placed = ws.openWindow(WindowId(4),
                               initLayout(pane(paneState, "Variables")))
    ck placed.refusedAs(wpPaneInTwoWindows) and
       placed.problem.id == some(paneId(paneState)) and
       placed.problem.window == some(WindowId(4))
    # Placed in the new window, docked in the existing one.
    let docked = apply(editorAndState(), cmdDock(paneState, leBottom))
    doAssert docked.kind == loApplied, $docked
    let withDock = multiWindow([docked.layout])
    let placedDocked = withDock.openWindow(WindowId(4),
                                           initLayout(pane(paneState)))
    ck placedDocked.refusedAs(wpPaneInTwoWindows)
    # Docked in the new window, placed in the existing one.
    let docksEditor = initLayout(pane(paneShell, "Shell"),
      @[DockedPane(id: paneId(paneEditor), edge: leLeft, order: 0)])
    let dockedNew = ws.openWindow(WindowId(4), docksEditor)
    ck dockedNew.refusedAs(wpPaneInTwoWindows) and
       dockedNew.problem.id == some(paneId(paneEditor))

  test "an id the set already has, or a single-window set, is refused":
    let ws = multiWindow([editorAndState()])
    let duplicate = ws.openWindow(WindowId(0), shellOnly())
    ck duplicate.refusedAs(wpDuplicateWindowId)
    let single = singleWindow(editorAndState())
    let second = single.openWindow(WindowId(4), shellOnly())
    ck second.refusedAs(wpSingleWindowOnly)

suite "WindowSet.closeWindow: never the last window":

  test "closing the only window is refused as wpNoWindows":
    let one = multiWindow([editorAndState()])
    ck one.closeWindow(WindowId(0)).refusedAs(wpNoWindows)
    let single = singleWindow(editorAndState())
    ck single.closeWindow(WindowId(0)).refusedAs(wpNoWindows)
    let two = multiWindow([editorAndState(), shellOnly()])
    ck two.closeWindow(WindowId(9)).refusedAs(wpUnknownWindow)

  test "closing the focused last window moves the focus to one still there":
    var ws = multiWindow([editorAndState(), shellOnly()])
    ws.focused = 1
    let o = ws.closeWindow(WindowId(1))
    ck o.kind == wsApplied
    if o.kind == wsApplied:
      ck o.windows.windows.len == 1 and o.windows.windows[0].id == WindowId(0)
      ck o.windows.focused == 0
      ck o.windows.isValid({paneEditor, paneState})
    ck ws.windows.len == 2

suite "WindowSet.focus: the focus moves, and only when it changes":

  test "focusing another window moves the focus; the focused one is a no-op":
    let ws = multiWindow([editorAndState(), shellOnly()])
    let o = ws.focus(WindowId(1))
    ck o.kind == wsApplied and o.windows.focused == 1
    if o.kind == wsApplied:
      ck key(o.windows.focusedLayout()) == key(shellOnly())
    ck ws.focus(WindowId(0)).kind == wsNoOp
    ck ws.focus(WindowId(9)).refusedAs(wpUnknownWindow)

suite "WindowSet persistence: the whole set comes back":

  test "every window's id, layout and bounds, the focus and the capacity":
    var ws = multiWindow([editorAndState(), shellOnly()])
    ws.windows[0].id = WindowId(7)
    ws.windows[1].id = WindowId(3)
    ws.windows[0].bounds =
      some(WindowBounds(x: 10, y: 20, width: 800, height: 600))
    ws.windows[1].bounds =
      some(WindowBounds(x: 1300, y: 40, width: 640, height: 480))
    ws.focused = 1
    let back = restoreWindowSet(saveWindowSet(ws))
    ck back.windows.len == 2 and back.focused == 1 and
       back.capacity == wcMultiWindow
    var same = back.windows.len == ws.windows.len
    if same:
      for i, w in ws.windows:
        let r = back.windows[i]
        if r.id != w.id or key(r.layout) != key(w.layout) or
            not sameBounds(r.bounds, w.bounds):
          same = false
    ck same

  test "a window with no bounds stays without, and the capacity is kept":
    let back = restoreWindowSet(saveWindowSet(singleWindow(editorAndState())))
    ck back.windows.len == 1 and back.windows[0].bounds.isNone
    ck back.capacity == wcSingleWindow and back.focused == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
