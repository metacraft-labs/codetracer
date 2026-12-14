## Focused headless checks for caption-bar session tab overflow.

import std/[strutils, tables, unittest]
import isonim/testing/mock_dom
import views/isonim_menu_shell_view
import views/isonim_session_tabs_view

proc findById(node: MockNode; id: string): MockNode =
  if node.kind == mnkElement and node.attributes.getOrDefault("id", "") == id:
    return node
  for child in node.children:
    let found = findById(child, id)
    if found != nil:
      return found

proc findByClass(node: MockNode; cls: string): MockNode =
  if node.kind == mnkElement:
    for part in node.attributes.getOrDefault("class", "").split(' '):
      if part == cls:
        return node
  for child in node.children:
    let found = findByClass(child, cls)
    if found != nil:
      return found

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.kind == mnkElement:
    for part in node.attributes.getOrDefault("class", "").split(' '):
      if part == cls:
        result.add(node)
        break
  for child in node.children:
    result.add(findAllByClass(child, cls))

proc press(node: MockNode; callbacks: SessionTabsCallbacks;
           tabs: seq[SessionTabRecord] = @[]): bool =
  ## A press on `node` as the desktop's one pointer listener performs it: the
  ## operation the element carries (`runCarriedOperation`), with the bar's
  ## `callbacks` and `tabs`. The element holds no handler of its own: a press
  ## is routed (Input-Routing-And-Keymaps.md section 5.1).
  doAssert node.eventListeners.len == 0 and node.eventHandlers.len == 0,
    "an element of the bar handles its own press"
  runCarriedOperation(callbacks, tabs, proc(name: string): string =
    node.attributes.getOrDefault(name))

suite "Caption session tabs overflow":
  test "menu shell owns the flex-row session-tab host":
    let r = MockRenderer()
    let panel = renderMenuShell[MockRenderer, MockNode](
      r,
      MenuShellModel(showNavigation: true, showWindowMenu: true))

    check findById(panel, NavigationMenuId) != nil
    check findById(panel, "isonim-debug-controls") != nil
    check findById(panel, "debug") != nil
    check findById(panel, SessionTabBarId) != nil
    check findByClass(panel, WindowMenuClass) != nil

  test "visible tabs stop at the supplied min-width capacity":
    let r = MockRenderer()
    let panel = renderSessionTabsPanel[MockRenderer, MockNode](
      r,
      @[
        SessionTabRecord(label: "Trace 1"),
        SessionTabRecord(label: "Trace 2"),
        SessionTabRecord(label: "Trace 3"),
        SessionTabRecord(label: "Trace 4"),
        SessionTabRecord(label: "Trace 5")
      ],
      activeIndex = 4,
      visibleTabCount = 2)

    check panel.attributes["class"] == SessionTabBarOverflowClass
    check findAllByClass(panel, SessionTabClass).len == 2
    check findByClass(panel, SessionTabOverflowClass) != nil
    check findByClass(panel, SessionTabAddClass) != nil

    let overflowItems = findAllByClass(panel, SessionTabOverflowItemClass)
    check overflowItems.len == 5
    check overflowItems[4].attributes["class"].contains("active")

  test "active overflow tab replaces the last visible tab":
    check visibleTabIndexes(tabCount = 5, activeIndex = 1,
      visibleTabCount = 3) == @[0, 1, 2]
    check visibleTabIndexes(tabCount = 5, activeIndex = 4,
      visibleTabCount = 3) == @[0, 1, 4]
    check visibleTabIndexes(tabCount = 5, activeIndex = 4,
      visibleTabCount = 1) == @[4]

    let r = MockRenderer()
    let panel = renderSessionTabsPanel[MockRenderer, MockNode](
      r,
      @[
        SessionTabRecord(label: "Trace 1"),
        SessionTabRecord(label: "Trace 2"),
        SessionTabRecord(label: "Trace 3"),
        SessionTabRecord(label: "Trace 4"),
        SessionTabRecord(label: "Trace 5")
      ],
      activeIndex = 4,
      visibleTabCount = 3)

    let visibleTabs = findAllByClass(panel, SessionTabClass)
    check visibleTabs.len == 3
    check findById(panel, "session-tab-0") != nil
    check findById(panel, "session-tab-1") != nil
    check findById(panel, "session-tab-2").isNil
    check findById(panel, "session-tab-4") != nil
    check findById(panel, "session-tab-4").attributes["class"].contains("active")

  test "overflow menu items can select tabs hidden from the bar":
    var selected: seq[int] = @[]
    let r = MockRenderer()
    let callbacks = SessionTabsCallbacks(
      onSelect: proc(index: int) = selected.add(index))
    let panel = renderSessionTabsPanel[MockRenderer, MockNode](
      r,
      @[
        SessionTabRecord(label: "Trace 1"),
        SessionTabRecord(label: "Trace 2"),
        SessionTabRecord(label: "Trace 3"),
        SessionTabRecord(label: "Trace 4")
      ],
      activeIndex = 0,
      visibleTabCount = 1,
      callbacks = callbacks)

    check findAllByClass(panel, SessionTabOverflowItemClass)[3].press(callbacks)
    check selected == @[3]

  test "same-workspace sub-tabs render numbered pills and loading/failed states even on a lone workspace tab":
    var selectedSub: seq[int] = @[]
    var dismissedSub: seq[int] = @[]
    let r = MockRenderer()
    let workspaceTabs = @[
        SessionTabRecord(
          label: "nimdemo",
          sessionIndex: 0,
          subTabs: @[
            SessionSubTabRecord(
              id: "0", sessionIndex: 0, number: 1, label: "nimdemo",
              tooltip: "nimdemo", kind: "main", state: sstReady, active: true),
            SessionSubTabRecord(
              id: "1", sessionIndex: 1, number: 2, label: "Macro: defOpcodes",
              tooltip: "Macro: defOpcodes — loading…", kind: "macro",
              state: sstLoading, active: false),
            SessionSubTabRecord(
              id: "2", sessionIndex: 2, number: 3, label: "Static block",
              tooltip: "Static block — failed: boom (click to dismiss)",
              kind: "static-block", state: sstFailed, active: false)
          ])
      ]
    let callbacks = SessionTabsCallbacks(
        onSelectSubTab: proc(tabIndex: int; sub: SessionSubTabRecord) =
          selectedSub.add(sub.sessionIndex),
        onDismissSubTab: proc(tabIndex: int; sub: SessionSubTabRecord) =
          dismissedSub.add(sub.sessionIndex))
    let panel = renderSessionTabsPanel[MockRenderer, MockNode](
      r,
      workspaceTabs,
      activeIndex = 0,
      visibleTabCount = 1,
      callbacks = callbacks)

    # Lone workspace tab with sub-tabs must NOT collapse under single-session.
    check panel.attributes["class"] == SessionTabBarSubTabsClass
    let tab = findById(panel, "session-tab-0")
    check tab != nil
    check tab.attributes["class"].contains("has-subtabs")

    let pills = findAllByClass(panel, "session-subtab")
    check pills.len == 3
    check pills[0].attributes["data-ct-subtab"] == "1"
    check pills[0].attributes["data-state"] == "ready"
    check pills[0].attributes["data-active"] == "true"
    check pills[1].attributes["data-ct-subtab"] == "2"
    check pills[1].attributes["data-state"] == "loading"
    check findByClass(pills[1], SessionSubTabSpinnerClass) != nil
    check pills[2].attributes["data-ct-subtab"] == "3"
    check pills[2].attributes["data-state"] == "failed"
    check findByClass(pills[2], SessionSubTabMarkClass) != nil

    check pills[0].press(callbacks, workspaceTabs)
    check pills[2].press(callbacks, workspaceTabs)
    check selectedSub == @[0]
    check dismissedSub == @[2]

  test "workspace tab title uses workspace folder name while adaptive sub-tabs expand with room and collapse to numbers when narrow":
    # Workspace tab title rules:
    # - Workspace folder or sub-tabs -> workspace basename (`failing-test`), not `static@19`.
    # - Standalone single-trace tab with no workspace folder -> program basename (`main.py`).
    check workspaceTabTitle("/tmp/failing-test", "", "/tmp/failing-test", "static@19", false, 0) == "failing-test"
    check workspaceTabTitle("", "", "/tmp/failing-test", "static@19", true, 0) == "failing-test"
    check workspaceTabTitle("", "/tmp/failing-test", "", "static@19", true, 0) == "failing-test"
    check workspaceTabTitle("", "", "/tmp/standalone", "/tmp/standalone/main.py", false, 0) == "main.py"

    let workspaceTabs = @[
      SessionTabRecord(
        label: "failing-test",
        sessionIndex: 0,
        subTabs: @[
          SessionSubTabRecord(
            id: "0", sessionIndex: 0, number: 1, label: "static@19",
            tooltip: "static@19", kind: "main", state: sstReady, active: false),
          SessionSubTabRecord(
            id: "1", sessionIndex: 1, number: 2, label: "Macro: defOpcodes",
            tooltip: "Macro: defOpcodes", kind: "macro", state: sstReady, active: false),
          SessionSubTabRecord(
            id: "2", sessionIndex: 2, number: 3,
            label: "Test: decodes positive sensor deltas",
            tooltip: "Test: decodes positive sensor deltas",
            kind: "test", state: sstReady, active: true)
        ])
    ]

    # Plenty of width -> expanded descriptive labels.
    check resolveSubTabDisplayMode(workspaceTabs, 800) == sstdExpanded
    let r = MockRenderer()
    let expandedPanel = renderSessionTabsPanel[MockRenderer, MockNode](
      r, workspaceTabs, activeIndex = 0, visibleTabCount = 1,
      subTabMode = sstdExpanded)
    check expandedPanel.attributes["data-subtab-mode"] == "expanded"
    check findByClass(expandedPanel, SessionTabLabelClass).textContent == "failing-test"
    let expPills = findAllByClass(expandedPanel, "session-subtab")
    check expPills.len == 3
    check expPills[0].attributes["data-subtab-mode"] == "expanded"
    check findByClass(expPills[0], SessionSubTabLabelClass).textContent == "static@19"
    check findByClass(expPills[1], SessionSubTabLabelClass).textContent == "defOpcodes"
    check findByClass(expPills[2], SessionSubTabLabelClass).textContent == "decodes positive sensor deltas"
    check expPills[2].attributes["data-subtab-kind"] == "test"
    check expPills[2].attributes["title"] == "Test: decodes positive sensor deltas"

    # Tight width -> automatically collapses to numeric pills (`1`, `2`, `3`) with full tooltips.
    check resolveSubTabDisplayMode(workspaceTabs, 260) == sstdCompact
    let compactPanel = renderSessionTabsPanel[MockRenderer, MockNode](
      r, workspaceTabs, activeIndex = 0, visibleTabCount = 1,
      subTabMode = sstdCompact)
    check compactPanel.attributes["data-subtab-mode"] == "compact"
    let cmpPills = findAllByClass(compactPanel, "session-subtab")
    check cmpPills.len == 3
    check cmpPills[0].attributes["data-subtab-mode"] == "compact"
    check findByClass(cmpPills[0], "session-subtab-num").textContent == "1"
    check findByClass(cmpPills[1], "session-subtab-num").textContent == "2"
    check findByClass(cmpPills[2], "session-subtab-num").textContent == "3"
    check cmpPills[0].attributes["title"] == "static@19"
    check cmpPills[1].attributes["title"] == "Macro: defOpcodes"
    check cmpPills[2].attributes["title"] == "Test: decodes positive sensor deltas"
