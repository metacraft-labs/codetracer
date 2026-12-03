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
      callbacks = SessionTabsCallbacks(
        onSelect: proc(index: int) = selected.add(index)))

    findAllByClass(panel, SessionTabOverflowItemClass)[3].fireEvent("click")
    check selected == @[3]

  test "same-workspace sub-tabs render numbered pills and loading/failed states even on a lone workspace tab":
    var selectedSub: seq[int] = @[]
    var dismissedSub: seq[int] = @[]
    let r = MockRenderer()
    let panel = renderSessionTabsPanel[MockRenderer, MockNode](
      r,
      @[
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
      ],
      activeIndex = 0,
      visibleTabCount = 1,
      callbacks = SessionTabsCallbacks(
        onSelectSubTab: proc(tabIndex: int; sub: SessionSubTabRecord) =
          selectedSub.add(sub.sessionIndex),
        onDismissSubTab: proc(tabIndex: int; sub: SessionSubTabRecord) =
          dismissedSub.add(sub.sessionIndex)))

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

    pills[0].fireEvent("click")
    pills[2].fireEvent("click")
    check selectedSub == @[0]
    check dismissedSub == @[2]
