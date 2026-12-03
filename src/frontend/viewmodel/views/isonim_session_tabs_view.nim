## IsoNim view for the global multi-session tab bar.
##
## The tab bar lives outside GoldenLayout and outside ``#ROOT`` so session
## switches cannot destroy it.  This view owns the tab DOM structure; callers
## provide plain records derived from ``Data.sessions`` and trigger a refresh
## when that session list, active index, or visible trace label changes.

import isonim/dsl/ui
import isonim/core/[signals, computation]
import isonim/dsl/components
import isonim/testing/mock_dom

# The generic procs expand the DSL at their caller.
export signals, computation, components

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

type
  SessionSubTabState* = enum
    sstReady = "ready"
    sstLoading = "loading"
    sstFailed = "failed"

  SessionSubTabRecord* = object
    ## One numbered trace sub-tab inside a same-workspace session tab
    ## (Multi-Window-Tab-Management.md §"Same-workspace trace sub-tabs and
    ## calm in-place loading").
    id*: string
    sessionIndex*: int
    number*: int
    label*: string
    tooltip*: string
    kind*: string
    state*: SessionSubTabState
    active*: bool

  SessionTabRecord* = object
    label*: string
    sessionIndex*: int = -1
    subTabs*: seq[SessionSubTabRecord]

  SessionTabsCallbacks* = object
    onSelect*: proc(index: int)
    onClose*: proc(index: int)
    onAdd*: proc()
    onToggleOverflow*: proc()
    onSelectSubTab*: proc(tabIndex: int; subTab: SessionSubTabRecord)
    onDismissSubTab*: proc(tabIndex: int; subTab: SessionSubTabRecord)

const
  SessionTabBarId* = "session-tab-bar"
  SessionTabBarClass* = "session-tab-bar"
  SessionTabBarSingleClass* = "session-tab-bar single-session"
  SessionTabBarOverflowClass* = "session-tab-bar has-overflow"
  SessionTabBarSubTabsClass* = "session-tab-bar has-subtabs"
  SessionTabMinWidthPx* = 96
  SessionTabButtonWidthPx* = 28
  SessionTabHorizontalPaddingPx* = 8
  SessionTabGapPx* = 2
  SessionTabClass* = "session-tab"
  SessionTabActiveClass* = "session-tab active"
  SessionTabLabelClass* = "session-tab-label"
  SessionTabCloseClass* = "session-tab-close"
  SessionSubTabsClass* = "session-subtabs ah-rec-switch"
  SessionSubTabClass* = "session-subtab ah-rec-button"
  SessionSubTabSpinnerClass* = "session-subtab-spinner"
  SessionSubTabMarkClass* = "session-subtab-mark"
  SessionTabAddClass* = "session-tab-add"
  SessionTabAddTitle* = "New tab"
    ## Accessible name / tooltip of the add-session control.
    ##
    ## `codetracer-specs/GUI/Multi-Window-Tab-Management.md` § Tab Behavior
    ## calls it 'The "+" button' that "opens a new empty tab (for loading a
    ## new trace)".  The plus glyph itself is drawn by
    ## `styles/components/session_tabs.styl` as a background image
    ## (`session_tab_add.svg`), so the button carries no text node; without
    ## this title the control has no name at all for a user hovering it, for
    ## a screen reader, or for a test.
  SessionTabOverflowClass* = "session-tab-overflow"
  SessionTabOverflowMenuClass* = "session-tab-overflow-menu"
  SessionTabOverflowItemClass* = "session-tab-overflow-item"
  SessionTabIdPrefix* = "session-tab-"

proc normalizedVisibleTabCount*(tabCount, visibleTabCount: int): int =
  if tabCount <= 0:
    0
  elif visibleTabCount < 0:
    tabCount
  else:
    max(0, min(tabCount, visibleTabCount))

proc hasTabOverflow*(tabCount, visibleTabCount: int): bool =
  normalizedVisibleTabCount(tabCount, visibleTabCount) < tabCount

proc visibleTabIndexes*(tabCount, activeIndex, visibleTabCount: int): seq[int] =
  ## Keep a selected tab visible without shrinking tabs below their minimum
  ## width. When an overflowed tab becomes active, it replaces the last visible
  ## tab and pushes that previous tab into the overflow menu.
  let visibleCount = normalizedVisibleTabCount(tabCount, visibleTabCount)
  if visibleCount <= 0:
    return @[]

  let active =
    if activeIndex >= 0 and activeIndex < tabCount: activeIndex
    else: 0
  if active < visibleCount:
    for i in 0 ..< visibleCount:
      result.add(i)
  elif visibleCount == 1:
    result.add(active)
  else:
    for i in 0 ..< visibleCount - 1:
      result.add(i)
    result.add(active)

proc tabShowsSubTabs*(tab: SessionTabRecord): bool =
  ## Show sub-tab pills when a workspace tab holds >= 2 traces or has a
  ## child trace currently loading.
  if tab.subTabs.len >= 2:
    return true
  for sub in tab.subTabs:
    if sub.state == sstLoading:
      return true
  false

proc hasVisibleSubTabs*(tabs: openArray[SessionTabRecord]): bool =
  for tab in tabs:
    if tabShowsSubTabs(tab):
      return true
  false

proc tabBarClass*(tabCount: int; visibleTabCount: int = -1;
                  hasSubTabs: bool = false): string =
  if tabCount <= 1 and not hasSubTabs:
    SessionTabBarSingleClass
  elif hasTabOverflow(tabCount, visibleTabCount):
    if hasSubTabs: SessionTabBarOverflowClass & " has-subtabs"
    else: SessionTabBarOverflowClass
  elif hasSubTabs:
    SessionTabBarSubTabsClass
  else:
    SessionTabBarClass

proc tabClass*(active: bool; hasSubTabs: bool = false): string =
  result = if active: SessionTabActiveClass else: SessionTabClass
  if hasSubTabs:
    result.add " has-subtabs"

proc subTabClass*(sub: SessionSubTabRecord): string =
  result = SessionSubTabClass & " ah-rec-" & $sub.state
  if sub.active:
    result.add " ah-rec-active is-active"
  case sub.state
  of sstLoading:
    result.add " is-loading"
  of sstFailed:
    result.add " is-failed"
  of sstReady:
    discard

proc invokeSelect(callbacks: SessionTabsCallbacks; index: int) =
  if not callbacks.onSelect.isNil:
    callbacks.onSelect(index)

proc invokeClose(callbacks: SessionTabsCallbacks; index: int) =
  if not callbacks.onClose.isNil:
    callbacks.onClose(index)

proc invokeAdd(callbacks: SessionTabsCallbacks) =
  if not callbacks.onAdd.isNil:
    callbacks.onAdd()

proc invokeToggleOverflow(callbacks: SessionTabsCallbacks) =
  if not callbacks.onToggleOverflow.isNil:
    callbacks.onToggleOverflow()

proc invokeSelectSubTab(callbacks: SessionTabsCallbacks; tabIndex: int;
                        sub: SessionSubTabRecord) =
  if sub.state == sstFailed and not callbacks.onDismissSubTab.isNil:
    callbacks.onDismissSubTab(tabIndex, sub)
  elif not callbacks.onSelectSubTab.isNil:
    callbacks.onSelectSubTab(tabIndex, sub)

proc tabSelectHandler(
    callbacks: SessionTabsCallbacks;
    index: int): proc() =
  let capturedIndex = index
  result = proc() = callbacks.invokeSelect(capturedIndex)

proc tabCloseHandler(
    callbacks: SessionTabsCallbacks;
    index: int): proc() =
  let capturedIndex = index
  result = proc() = callbacks.invokeClose(capturedIndex)

proc subTabSelectHandler(
    callbacks: SessionTabsCallbacks;
    tabIndex: int;
    sub: SessionSubTabRecord): proc() =
  let capturedTabIndex = tabIndex
  let capturedSub = sub
  result = proc() = callbacks.invokeSelectSubTab(capturedTabIndex, capturedSub)

when defined(js):
  proc stopPropagation(ev: isonim_dom.Event) {.importcpp: "#.stopPropagation()".}

proc renderSubTabButton[R, N](
    r: R;
    tabIndex: int;
    sub: SessionSubTabRecord;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  let tip = if sub.tooltip.len > 0: sub.tooltip
            elif sub.label.len > 0: sub.label
            else: "Trace " & $sub.number
  let kindAttr = if sub.kind.len > 0: sub.kind else: "trace"
  let activeAttr = if sub.active: "true" else: "false"
  var pill: N
  result = ui(r):
    button(ref = pill,
           `type` = "button",
           class = subTabClass(sub),
           title = tip,
           `aria-label` = tip,
           `data-ct-subtab` = $sub.number,
           `data-subtab-id` = sub.id,
           `data-subtab-kind` = kindAttr,
           `data-state` = $sub.state,
           `data-active` = activeAttr,
           onclick = subTabSelectHandler(callbacks, tabIndex, sub)):
      span(class = "session-subtab-num"):
        text $sub.number
      if sub.state == sstLoading:
        span(class = SessionSubTabSpinnerClass, `aria-hidden` = "true"):
          discard
      elif sub.state == sstFailed:
        span(class = SessionSubTabMarkClass, `aria-hidden` = "true"):
          text "\xC3\x97"
  when defined(js):
    when N is isonim_dom.Element:
      # Inside a workspace tab: selecting a sub-tab does not also trigger
      # the parent tab's click handler.
      isonim_dom.addEventListener(isonim_dom.Node(pill), cstring"click",
        proc(ev: isonim_dom.Event) = ev.stopPropagation())

proc renderSessionTab[R, N](
    r: R;
    tab: SessionTabRecord;
    index: int;
    active: bool;
    multiSession: bool;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  var closeBtn: N
  var subTabsHost: N
  let showSubTabs = tabShowsSubTabs(tab)
  result = ui(r):
    tdiv(class = tabClass(active, showSubTabs),
         id = SessionTabIdPrefix & $index,
         onclick = tabSelectHandler(callbacks, index)):
      span(class = SessionTabLabelClass):
        text tab.label
      if showSubTabs:
        tdiv(ref = subTabsHost,
             class = SessionSubTabsClass,
             role = "group",
             `aria-label` = "Workspace traces"):
          discard
      if multiSession:
        span(ref = closeBtn, class = SessionTabCloseClass, title = "Close tab",
             onclick = tabCloseHandler(callbacks, index)):
          discard
  if showSubTabs:
    for sub in tab.subTabs:
      r.appendChild(subTabsHost,
        renderSubTabButton[R, N](r, index, sub, callbacks))
  when defined(js):
    when N is isonim_dom.Element:
      if multiSession:
        # Stopped here: the tab's own click would select the tab being closed.
        isonim_dom.addEventListener(isonim_dom.Node(closeBtn), cstring"click",
          proc(ev: isonim_dom.Event) = ev.stopPropagation())

proc renderAddButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  ui(r):
    button(class = "ct-button-image-sm-secondary ct-button-no-border session-tab-add",
           title = SessionTabAddTitle,
           onclick = proc() = callbacks.invokeAdd()):
      discard

proc renderOverflowMenu[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  result = ui(r):
    tdiv(class = SessionTabOverflowMenuClass):
      discard
  for i, tab in tabs:
    let itemClass = SessionTabOverflowItemClass &
      (if i == activeIndex: " active" else: "")
    let item = ui(r):
      tdiv(class = itemClass,
           onclick = tabSelectHandler(callbacks, i)):
        text tab.label
    r.appendChild(result, item)

proc renderOverflowButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  ui(r):
    tdiv(class = SessionTabOverflowClass, title = "Show all tabs",
         onclick = proc() = callbacks.invokeToggleOverflow()):
      # Empty: the Design System's chevron-down is painted by the stylesheet
      # (`.session-tab-overflow::before`), not typed as a character.
      discard

proc renderSessionTabsPanel*[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    visibleTabCount: int = -1;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks()): N =
  ## The session tab bar, for every renderer. `tabs` is a value the caller
  ## re-derives and redraws (`renderSessionTabsInto`). Each handler is built
  ## by a factory (`tabSelectHandler`), so every row's closure owns its index.
  mixin createElement, createTextNode, setAttribute, appendChild
  let multiSession = tabs.len > 1
  let hasSubTabs = hasVisibleSubTabs(tabs)
  let visibleCount = normalizedVisibleTabCount(tabs.len, visibleTabCount)
  let visibleIndexes = visibleTabIndexes(tabs.len, activeIndex, visibleCount)
  result = ui(r):
    tdiv(id = SessionTabBarId, class = tabBarClass(tabs.len, visibleCount, hasSubTabs))
  for i in visibleIndexes:
    r.appendChild(result,
      renderSessionTab[R, N](r, tabs[i], i, i == activeIndex, multiSession,
                             callbacks))
  r.appendChild(result, renderOverflowButton[R, N](r, callbacks))
  r.appendChild(result, renderAddButton[R, N](r, callbacks))
  r.appendChild(result, renderOverflowMenu[R, N](r, tabs, activeIndex, callbacks))

proc renderSessionTabsInto*[R, N](
    r: R;
    container: N;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    visibleTabCount: int = -1;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks()) =
  ## Redraw the tab bar into the menu shell's `#session-tab-bar` host, for a
  ## renderer other than the browser's: the host is emptied and given the
  ## bar's class, and the bar's children are moved into it, as the browser's
  ## overload below does with the DOM's own calls.
  mixin clearChildren, setAttribute, firstChild, nextSibling, isNilNode,
    appendChild
  r.clearChildren(container)
  let hasSubTabs = hasVisibleSubTabs(tabs)
  let visibleCount = normalizedVisibleTabCount(tabs.len, visibleTabCount)
  r.setAttribute(container, "class", tabBarClass(tabs.len, visibleCount, hasSubTabs))
  let panel = renderSessionTabsPanel[R, N](
    r, tabs, activeIndex, visibleCount, callbacks)
  var child = r.firstChild(panel)
  while not r.isNilNode(child):
    # Read before the move: `appendChild` detaches `child` from the panel.
    let next = r.nextSibling(child)
    r.appendChild(container, child)
    child = next

when defined(js):
  proc renderSessionTabsInto*(
      r: WebRenderer;
      container: isonim_dom.Element;
      tabs: seq[SessionTabRecord];
      activeIndex: int;
      visibleTabCount: int = -1;
      callbacks: SessionTabsCallbacks = SessionTabsCallbacks()) =
    let containerNode = isonim_dom.Node(container)
    while not isonim_dom.isNodeNil(containerNode.firstChild):
      discard isonim_dom.removeChild(containerNode, containerNode.firstChild)

    let hasSubTabs = hasVisibleSubTabs(tabs)
    let visibleCount = normalizedVisibleTabCount(tabs.len, visibleTabCount)
    r.setAttribute(container, "class", tabBarClass(tabs.len, visibleCount, hasSubTabs))
    let panel = renderSessionTabsPanel[WebRenderer, isonim_dom.Element](
      r, tabs, activeIndex, visibleCount, callbacks)
    let panelNode = isonim_dom.Node(panel)
    while not isonim_dom.isNodeNil(panelNode.firstChild):
      discard isonim_dom.appendChild(containerNode, panelNode.firstChild)
